#!/usr/bin/env bash
# teardown-lab2.sh
# Full Lab 2 teardown: terraform destroy plus the resources Terraform does not own.
#
# WHY THIS SCRIPT EXISTS
# `terraform destroy` alone does NOT fully tear down Lab 2. Six things are
# created outside Terraform's state and are left behind:
#
#   1. Glue ENIs            - orphaned in the private subnet after job runs;
#                             block subnet and security group deletion
#                             (removed BEFORE destroy so it does not hang)
#   2. SageMaker EFS        - Studio creates a filesystem Terraform never sees;
#                             KEEPS BILLING and its mount target blocks the subnet
#   3. SageMaker NFS SGs    - two auto-created security groups block VPC deletion
#   4. S3 object versions   - versioned bucket cannot be deleted while non-empty
#   5. Feature Store catalog- the sagemaker_featurestore Glue database and table
#   6. SageMaker lineage    - the contexts and artifact created by the feature group
#                             (and ONLY those); they survive DeleteFeatureGroup and
#                             must have their associations removed before they
#                             will delete
#
# Items 1-3 make destroy hang for 10+ minutes before failing. Item 2 is the one
# that actually costs money after you think you are done.
#
# SCOPE (local fix, 2026-11-29): every cleanup outside Terraform is limited to
# THIS project's domain IDs, home EFS and VPC, recorded in step 0 before the
# destroy. The kit version deleted every EFS and every nfs-d-* security group in
# the account, which destroyed another project's Studio home filesystem. Shared
# resources (the sagemaker_featurestore database, /aws-glue/* log groups) are
# only removed when nothing else uses them.
#
# Usage: bash scripts/teardown-lab2.sh
# Prerequisites: AWS CLI authenticated against the lab account.

set -uo pipefail

# Local fix (Windows): aws.exe ends every output line with CR, which turns each
# value read by a `for x in $(aws ...)` loop into "id\r" and makes the follow-up
# call fail silently. Strip it for every call.
aws () { command aws "$@" | tr -d '\r'; }

REGION="${AWS_DEFAULT_REGION:-us-east-1}"
PROJECT="${PROJECT:-northstar}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
TF_DIR="infrastructure/environments/${ENVIRONMENT}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null)
# Without credentials every step below fails quietly and the final check used
# to report OK anyway (2026-10-01). Stop here instead.
if [ -z "${ACCOUNT_ID}" ]; then
  echo "==> ERROR: AWS CLI is not authenticated (aws sts get-caller-identity failed)."
  echo "    Check AWS_PROFILE / credentials and re-run. Nothing was deleted."
  exit 1
fi
BUCKET="${PROJECT}-${ENVIRONMENT}-data-${ACCOUNT_ID}"

echo "==> Lab 2 teardown"
echo "    Account : ${ACCOUNT_ID}"
echo "    Region  : ${REGION}"
echo "    Bucket  : ${BUCKET}"
echo ""

# ── 0. Scope: record what belongs to THIS project before anything is deleted ──
# Every cleanup step below is limited to these IDs. The account can hold other
# projects' SageMaker domains, EFS filesystems, NFS security groups and Glue
# jobs. On 2026-11-29 the unscoped version of steps 4 and 5 deleted another
# project's Studio home EFS (no backup) and its NFS security groups. Never
# select by "everything of this type in the account" again.
P="${PROJECT}-${ENVIRONMENT}"
DOMAIN_IDS=$(aws sagemaker list-domains \
  --query "Domains[?starts_with(DomainName, '${P}-')].DomainId" --output text 2>/dev/null | tr '\t' ' ')
HOME_EFS=""
for d in ${DOMAIN_IDS}; do
  HOME_EFS="${HOME_EFS} $(aws sagemaker describe-domain --domain-id "${d}" \
    --query HomeEfsFileSystemId --output text 2>/dev/null)"
done
VPC_IDS=$(aws ec2 describe-vpcs \
  --filters "Name=tag:Project,Values=${PROJECT}" "Name=tag:Environment,Values=${ENVIRONMENT}" \
  --query 'Vpcs[].VpcId' --output text 2>/dev/null | tr '\t' ' ')
echo "[0/7] Scope (only these are touched outside Terraform):"
echo "      domains : ${DOMAIN_IDS:-none}"
echo "      home EFS: ${HOME_EFS:-none}"
echo "      VPCs    : ${VPC_IDS:-none}"
OTHER_DOMAINS=$(aws sagemaker list-domains \
  --query "Domains[?!starts_with(DomainName, '${P}-')].DomainName" --output text 2>/dev/null)
[ -n "${OTHER_DOMAINS}" ] && echo "      left alone: other domains in this account: ${OTHER_DOMAINS}"

in_list () { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

# Glue ENIs left "available" by job runs, in THIS project's VPC only.
delete_glue_enis () {
  for v in ${VPC_IDS}; do
    for eni in $(aws ec2 describe-network-interfaces \
        --filters "Name=status,Values=available" "Name=vpc-id,Values=${v}" \
        --query "NetworkInterfaces[?contains(Description, 'Glue')].NetworkInterfaceId" \
        --output text 2>/dev/null); do
      aws ec2 delete-network-interface --network-interface-id "${eni}" >/dev/null 2>&1 \
        && echo "      deleted ENI ${eni}"
    done
  done
}

# An EFS is this project's only if it is a recorded domain's home EFS, is
# tagged by SageMaker for one of the recorded domains, or has a mount target
# in this project's VPC.
efs_is_ours () {
  in_list "$1" "${HOME_EFS}" && return 0
  tag=$(aws efs describe-file-systems --file-system-id "$1" \
    --query "FileSystems[0].Tags[?Key=='ManagedByAmazonSageMakerResource'].Value | [0]" --output text 2>/dev/null)
  for d in ${DOMAIN_IDS}; do case "${tag}" in *"${d}"*) return 0 ;; esac; done
  for v in ${VPC_IDS}; do
    n=$(aws efs describe-mount-targets --file-system-id "$1" \
      --query "length(MountTargets[?VpcId=='${v}'])" --output text 2>/dev/null)
    [ "${n:-0}" != "0" ] && return 0
  done
  return 1
}

# NFS security groups SageMaker creates per domain: named for the domain ID,
# or sitting in this project's VPC.
our_nfs_sgs () {
  for sg_vpc in $(aws ec2 describe-security-groups \
      --query "SecurityGroups[?contains(GroupName, 'nfs-d-')].[GroupId,VpcId,GroupName]" \
      --output text 2>/dev/null | awk '{print $1"|"$2"|"$3}'); do
    id=${sg_vpc%%|*}; rest=${sg_vpc#*|}; vpc=${rest%%|*}; name=${rest#*|}
    mine=0
    in_list "${vpc}" "${VPC_IDS}" && mine=1
    for d in ${DOMAIN_IDS}; do case "${name}" in *"${d}"*) mine=1 ;; esac; done
    [ "${mine}" = "1" ] && echo "${id}"
  done
}

# ── 1. Empty the versioned data bucket ─────────────────────────────────────────
# Do this BEFORE destroy so the S3 delete does not fail with BucketNotEmpty.
# The data bucket is kept by default: it is detached from Terraform state so
# destroy leaves it (and the Lab 2 data) alone. Rebuild with
# `bash scripts/data-bucket.sh attach` before `terraform apply`.
# PERSIST_DATA=0 restores the old behavior and wipes the bucket.
if [ "${PERSIST_DATA:-1}" = "1" ]; then
  echo "[1/7] Keeping ${BUCKET}: detaching it from Terraform state"
  bash "$(dirname "$0")/data-bucket.sh" detach || { echo "      detach failed - aborting before destroy"; exit 1; }
elif aws s3api head-bucket --bucket "${BUCKET}" 2>/dev/null; then
  echo "[1/7] Emptying ${BUCKET} (all versions and delete markers)"
  for key in Versions DeleteMarkers; do
    while true; do
      payload=$(aws s3api list-object-versions --bucket "${BUCKET}" --max-keys 500 \
        --output json --query "{Objects: ${key}[].{Key:Key,VersionId:VersionId}}" 2>/dev/null)
      count=$(echo "${payload}" | python3 -c "import sys,json; o=json.load(sys.stdin).get('Objects'); print(len(o) if o else 0)" 2>/dev/null || echo 0)
      [ "${count}" = "0" ] && break
      aws s3api delete-objects --bucket "${BUCKET}" --delete "${payload}" >/dev/null 2>&1
      echo "      removed ${count} ${key}"
    done
  done
else
  echo "[1/7] Bucket ${BUCKET} not present - skipping"
fi

# ── 2. Delete the Feature Store Glue catalog database ─────────────────────────
# Created automatically by the offline store; not in Terraform state.
# sagemaker_featurestore is SHARED by every feature group in the account: drop
# only this project's tables, and the database only if nothing else is left in it.
echo "[2/7] Removing this project's Feature Store Glue catalog tables"
if aws glue get-database --name sagemaker_featurestore >/dev/null 2>&1; then
  FG_TABLE_PREFIX=$(echo "${P}-customer-features" | tr '-' '_')
  for t in $(aws glue get-tables --database-name sagemaker_featurestore \
      --query "TableList[?starts_with(Name, '${FG_TABLE_PREFIX}')].Name" --output text 2>/dev/null); do
    aws glue delete-table --database-name sagemaker_featurestore --name "${t}" >/dev/null 2>&1 \
      && echo "      deleted table sagemaker_featurestore.${t}"
  done
  left=$(aws glue get-tables --database-name sagemaker_featurestore \
    --query 'length(TableList)' --output text 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')
  if [ "${left}" = "0" ]; then
    aws glue delete-database --name sagemaker_featurestore >/dev/null 2>&1 \
      && echo "      deleted empty database sagemaker_featurestore"
  else
    echo "      kept sagemaker_featurestore: ${left} table(s) from other feature groups"
  fi
else
  echo "      not present"
fi

# ── 2b. Orphaned Glue ENIs, BEFORE destroy ────────────────────────────────────
# Every Glue job run inside the VPC leaves its network interfaces behind in
# "available" state. They pin the private subnet and the security group, and
# terraform destroy waits about ten minutes on each before giving up. Detached
# interfaces are safe to delete; do it first so destroy finishes in one pass.
echo "[2b/7] Removing orphaned Glue network interfaces (this project's VPC only)"
delete_glue_enis

# ── 3. terraform destroy ───────────────────────────────────────────────────────
echo "[3/7] terraform destroy"
mkdir -p docs
terraform -chdir="${TF_DIR}" destroy -auto-approve -input=false ${TF_DESTROY_ARGS:-} 2>&1 \
  | tee docs/lab_2/lab2-destroy-output.txt | tail -5

# ── 4. Orphaned SageMaker EFS (the one that keeps billing) ────────────────────
# With retention_policy { home_efs_file_system = "Delete" } on the Domain this
# finds nothing. It stays here for Domains created without it.
echo "[4/7] Removing this project's orphaned SageMaker Studio EFS filesystems"
for fs in $(aws efs describe-file-systems --query 'FileSystems[*].FileSystemId' --output text 2>/dev/null); do
  if ! efs_is_ours "${fs}"; then
    echo "      left alone: ${fs} (not this project's domain or VPC)"
    continue
  fi
  for mt in $(aws efs describe-mount-targets --file-system-id "${fs}" \
                --query 'MountTargets[*].MountTargetId' --output text 2>/dev/null); do
    aws efs delete-mount-target --mount-target-id "${mt}" >/dev/null 2>&1 \
      && echo "      deleted mount target ${mt}"
  done
  # Mount targets must be fully gone before the filesystem will delete.
  for _ in $(seq 1 30); do
    remaining=$(aws efs describe-mount-targets --file-system-id "${fs}" \
                  --query 'length(MountTargets)' --output text 2>/dev/null || echo 0)
    [ "${remaining}" = "0" ] && break
    sleep 5
  done
  aws efs delete-file-system --file-system-id "${fs}" >/dev/null 2>&1 \
    && echo "      deleted filesystem ${fs}"
done

# ── 5. Orphaned Glue ENIs and SageMaker NFS security groups ───────────────────
echo "[5/7] Removing this project's orphaned ENIs and SageMaker NFS security groups"
delete_glue_enis

OUR_SGS=$(our_nfs_sgs)
for sg in ${OUR_SGS}; do
  # These two reference each other, so strip rules before deleting.
  perms=$(aws ec2 describe-security-groups --group-ids "${sg}" \
            --query 'SecurityGroups[0].IpPermissions' --output json 2>/dev/null)
  [ "${perms}" != "[]" ] && aws ec2 revoke-security-group-ingress \
    --group-id "${sg}" --ip-permissions "${perms}" >/dev/null 2>&1
  eperms=$(aws ec2 describe-security-groups --group-ids "${sg}" \
            --query 'SecurityGroups[0].IpPermissionsEgress' --output json 2>/dev/null)
  [ "${eperms}" != "[]" ] && aws ec2 revoke-security-group-egress \
    --group-id "${sg}" --ip-permissions "${eperms}" >/dev/null 2>&1
done
for sg in ${OUR_SGS}; do
  aws ec2 delete-security-group --group-id "${sg}" >/dev/null 2>&1 \
    && echo "      deleted security group ${sg}"
done

# If destroy failed earlier because of the above, a second pass now succeeds.
if grep -q "Error:" docs/lab_2/lab2-destroy-output.txt 2>/dev/null; then
  echo "      re-running destroy now that blockers are cleared"
  terraform -chdir="${TF_DIR}" destroy -auto-approve -input=false ${TF_DESTROY_ARGS:-} 2>&1 \
    | tee -a docs/lab_2/lab2-destroy-output.txt | tail -3
fi

# ── 6. Orphaned SageMaker lineage entities ────────────────────────────────────
# Feature Store creates lineage contexts and a DataSet artifact. DeleteFeatureGroup
# leaves them behind, and they refuse to delete while associations exist, so the
# association graph has to be unwound first.
echo "[6/7] Removing Lab 2's SageMaker lineage (feature group only)"
# ONLY the lineage Lab 2's feature group creates. Observed on a rebuild
# (2026-11-07): creating northstar-dev-customer-features adds three contexts
# named "<feature group>-<epoch>", "...-feature-group-pipeline" and
# "...-feature-group-pipeline-version", and one DataSet artifact whose source
# is the feature group's offline-store prefix. They survive DeleteFeatureGroup.
#
# This step used to unlink and delete EVERY lineage context and artifact in
# the account. Run after Lab 4, that deleted the Model Registry's own lineage
# (the model-package-group context, 2026-11-07) and the endpoint lineage of
# whatever Lab 5 had deployed. Lineage is metadata and is never billed, so
# nothing outside Lab 2 is worth that risk. Do not widen the filters below.
FG="${PROJECT}-${ENVIRONMENT}-customer-features"
lab2_ctx=$(aws sagemaker list-contexts \
  --query "ContextSummaries[?starts_with(ContextName, '${FG}-')].ContextArn" --output text 2>/dev/null | tr '\t' '\n')
lab2_art=$(aws sagemaker list-artifacts \
  --query "ArtifactSummaries[?contains(Source.SourceUri, '/offline-store/${FG}-')].ArtifactArn" --output text 2>/dev/null | tr '\t' '\n')
for arn in ${lab2_ctx} ${lab2_art}; do
  [ -z "${arn}" ] || [ "${arn}" = "None" ] && continue
  # Associations in both directions block deletion.
  for side in --destination-arn --source-arn; do
    aws sagemaker list-associations ${side} "${arn}" \
      --query 'AssociationSummaries[*].[SourceArn,DestinationArn]' --output text 2>/dev/null | \
    while read -r src dst; do
      [ -z "${src}" ] && continue
      aws sagemaker delete-association --source-arn "${src}" --destination-arn "${dst}" >/dev/null 2>&1 \
        && echo "      unlinked ${src##*/} -> ${dst##*/}"
    done
  done
done
for a in ${lab2_art}; do
  [ -z "${a}" ] || [ "${a}" = "None" ] && continue
  aws sagemaker delete-artifact --artifact-arn "${a}" >/dev/null 2>&1 && echo "      deleted artifact ${a##*/}"
done
for c in ${lab2_ctx}; do
  [ -z "${c}" ] || [ "${c}" = "None" ] && continue
  aws sagemaker delete-context --context-name "${c##*/}" >/dev/null 2>&1 && echo "      deleted context ${c##*/}"
done

# Glue's default log groups are shared by every Glue job and crawler in the
# account. Delete them only when no Glue jobs or crawlers remain at all.
glue_left=$(( $(aws glue list-jobs --query 'length(JobNames)' --output text 2>/dev/null | awk '{ s += $1 } END { print s + 0 }') \
            + $(aws glue list-crawlers --query 'length(CrawlerNames)' --output text 2>/dev/null | awk '{ s += $1 } END { print s + 0 }') ))
if [ "${glue_left}" = "0" ]; then
  for lg in /aws-glue/crawlers /aws-glue/jobs/error /aws-glue/jobs/logs-v2 /aws-glue/jobs/output; do
    aws logs delete-log-group --log-group-name "${lg}" >/dev/null 2>&1 && echo "      deleted log group ${lg}"
  done
else
  echo "      kept /aws-glue/* log groups: ${glue_left} other Glue job(s)/crawler(s) still use them"
fi

# ── 7. Verify nothing billable survives ───────────────────────────────────────
echo "[7/7] Verifying teardown"
fail=0
# The CLI applies --query per page of a paginated response, so `length(...)`
# can print one number per page. Sum whatever comes back.
#
# A failed AWS call is a FAILED check, never "OK". Piping straight into awk
# turned an error (expired credentials, wrong profile) into "0 -> OK", so the
# teardown could report clean while resources were still billing (2026-10-01).
check () {
  if ! raw=$(eval "$2" 2>/dev/null); then
    printf "      %-22s CHECK FAILED (AWS call errored; credentials/region?)\n" "$1"; fail=1; return
  fi
  n=$(printf '%s\n' "${raw}" | awk '{ s += $1 } END { print s + 0 }')
  if [ "${n}" = "0" ]; then
    printf "      %-22s OK\n" "$1"
  else
    printf "      %-22s STILL PRESENT: %s\n" "$1" "${n}"; fail=1
  fi
}
# Every check counts THIS project's resources only (tag Project, or the
# ${P}- name prefix). Counting the whole account flagged another project's
# domain as "STILL PRESENT" on 2026-11-29.
our_efs_count () {
  n=0
  for fs in $(aws efs describe-file-systems --query 'FileSystems[*].FileSystemId' --output text) ; do
    efs_is_ours "${fs}" && n=$((n+1))
  done
  echo "${n}"
}
check "NAT gateways"      "aws ec2 describe-nat-gateways --filter Name=state,Values=available,pending Name=tag:Project,Values=${PROJECT} --query 'length(NatGateways)' --output text"
check "Elastic IPs"       "aws ec2 describe-addresses --filters Name=tag:Project,Values=${PROJECT} --query 'length(Addresses)' --output text"
check "SageMaker domains" "aws sagemaker list-domains --query \"length(Domains[?starts_with(DomainName, '${P}-')])\" --output text"
check "Feature groups"    "aws sagemaker list-feature-groups --name-contains ${P}- --query 'length(FeatureGroupSummaries)' --output text"
check "EFS filesystems"   "our_efs_count"
check "Glue jobs"         "aws glue list-jobs --query \"length(JobNames[?starts_with(@, '${P}-')])\" --output text"
check "NorthStar VPCs"    "aws ec2 describe-vpcs --filters Name=tag:Project,Values=${PROJECT} --query 'length(Vpcs)' --output text"
# Lineage contexts and artifacts are metadata: SageMaker does not bill for
# them, and leftovers do not block the next terraform apply (re-applied with 33
# present on 2026-11-07). Step 6 removes Lab 2's own; everything else belongs
# to other labs -- chiefly the Model Registry packages Lab 4 created and Lab 5
# deploys -- and is left alone on purpose. Counting them as
# STILL PRESENT failed this teardown for every account that had a Lab 4
# package, with "Resources may still be billing" when nothing was (35 left,
# 2026-11-07). Report the count; never fail on it. A failed AWS call still
# fails, as in check().
info () {
  if ! raw=$(eval "$2" 2>/dev/null); then
    printf "      %-22s CHECK FAILED (AWS call errored; credentials/region?)\n" "$1"; fail=1; return
  fi
  n=$(printf '%s\n' "${raw}" | awk '{ s += $1 } END { print s + 0 }')
  printf "      %-22s %s left (metadata, not billed; not a failure)\n" "$1" "${n}"
}
info  "Lineage contexts"  "aws sagemaker list-contexts --query 'length(ContextSummaries)' --output text"
info  "Lineage artifacts" "aws sagemaker list-artifacts --query 'length(ArtifactSummaries)' --output text"
# EFS that is NOT provably this project's is never deleted, so an orphan from a
# domain whose ID was not recorded (deleted in an earlier, interrupted run)
# would go unseen. List the others so a person can decide; never fail on them.
OTHER_EFS=""
for fs in $(aws efs describe-file-systems --query 'FileSystems[*].FileSystemId' --output text 2>/dev/null); do
  efs_is_ours "${fs}" || OTHER_EFS="${OTHER_EFS} ${fs}($(aws efs describe-file-systems --file-system-id "${fs}" \
    --query "FileSystems[0].Tags[?Key=='ManagedByAmazonSageMakerResource'].Value | [0]" --output text 2>/dev/null | sed 's#.*/##'))"
done
printf "      %-22s %s\n" "Other EFS (untouched)" "${OTHER_EFS:- none}"
check "Glue databases"    "aws glue get-databases --query \"length(DatabaseList[?Name=='$(echo "${P}" | tr '-' '_')'])\" --output text"

echo ""
if [ "${fail}" = "0" ]; then
  echo "==> Teardown complete. No billable Lab 2 resources remain."
  echo "    The Terraform state bucket is intentionally retained for Lab 3."
else
  echo "==> WARNING: teardown NOT verified. Fix anything marked STILL PRESENT or"
  echo "    CHECK FAILED and re-run. Resources may still be billing."
  exit 1
fi
