#!/usr/bin/env bash
# One-time AWS setup for the HR Assistant frontend.
# Creates: private S3 bucket, CloudFront distribution with Origin Access
# Control, and adds S3/CloudFront deploy permissions to the shared
# GitHub OIDC deploy role (created by the backend bootstrap).
# Idempotent: safe to re-run; existing resources are reused.
#
# Usage:
#   ./infra/bootstrap.sh
# Override defaults with env vars, e.g.:
#   AWS_REGION=ap-south-1 FRONTEND_S3_BUCKET=my-bucket ./infra/bootstrap.sh
set -euo pipefail

AWS_REGION="${AWS_REGION:-ap-south-1}"
DEPLOY_ROLE_NAME="${DEPLOY_ROLE_NAME:-github-ai-hr-assistant-deploy}"

echo "==> Checking AWS login..."
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
echo "    Account: ${ACCOUNT_ID}, Region: ${AWS_REGION}"

FRONTEND_S3_BUCKET="${FRONTEND_S3_BUCKET:-ai-hr-assistant-frontend-${ACCOUNT_ID}}"
echo "==> Ensuring S3 bucket '${FRONTEND_S3_BUCKET}'..."
if aws s3api head-bucket --bucket "${FRONTEND_S3_BUCKET}" 2>/dev/null; then
  echo "    Already exists."
else
  if [ "${AWS_REGION}" = "us-east-1" ]; then
    aws s3api create-bucket --bucket "${FRONTEND_S3_BUCKET}" --region "${AWS_REGION}" >/dev/null
  else
    aws s3api create-bucket --bucket "${FRONTEND_S3_BUCKET}" --region "${AWS_REGION}" \
      --create-bucket-configuration LocationConstraint="${AWS_REGION}" >/dev/null
  fi
  echo "    Created."
fi
aws s3api put-public-access-block --bucket "${FRONTEND_S3_BUCKET}" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
echo "    Public access blocked (CloudFront OAC only)."

echo "==> Looking for an existing CloudFront distribution for this bucket..."
DISTRIBUTION_ID="$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Origins.Items[?DomainName=='${FRONTEND_S3_BUCKET}.s3.${AWS_REGION}.amazonaws.com']].Id | [0]" \
  --output text)"
if [ -z "${DISTRIBUTION_ID}" ] || [ "${DISTRIBUTION_ID}" = "None" ]; then
  echo "==> Creating Origin Access Control..."
  OAC_ID="$(aws cloudfront create-origin-access-control \
    --origin-access-control-config \
    "Name=${FRONTEND_S3_BUCKET}-oac,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3" \
    --query OriginAccessControl.Id --output text)"
  echo "    OAC: ${OAC_ID}"

  echo "==> Creating CloudFront distribution..."
  DIST_CONFIG="$(mktemp)"
  cat > "${DIST_CONFIG}" <<EOF
{
  "CallerReference": "${FRONTEND_S3_BUCKET}-$(date +%s)",
  "Comment": "HR Assistant frontend",
  "Enabled": true,
  "DefaultRootObject": "index.html",
  "Origins": {
    "Quantity": 1,
    "Items": [
      {
        "Id": "s3-origin",
        "DomainName": "${FRONTEND_S3_BUCKET}.s3.${AWS_REGION}.amazonaws.com",
        "S3OriginConfig": {"OriginAccessIdentity": ""},
        "OriginAccessControlId": "${OAC_ID}"
      }
    ]
  },
  "DefaultCacheBehavior": {
    "TargetOriginId": "s3-origin",
    "ViewerProtocolPolicy": "redirect-to-https",
    "AllowedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"], "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}},
    "CachePolicyId": "658327ea-f89d-4fab-a63d-7e88639e58f6",
    "Compress": true
  },
  "CustomErrorResponses": {
    "Quantity": 2,
    "Items": [
      {"ErrorCode": 403, "ResponsePagePath": "/index.html", "ResponseCode": "200", "ErrorCachingMinTTL": 60},
      {"ErrorCode": 404, "ResponsePagePath": "/index.html", "ResponseCode": "200", "ErrorCachingMinTTL": 60}
    ]
  }
}
EOF
  DISTRIBUTION_ID="$(aws cloudfront create-distribution \
    --distribution-config "file://${DIST_CONFIG}" \
    --query Distribution.Id --output text)"
  rm -f "${DIST_CONFIG}"
  echo "    Distribution: ${DISTRIBUTION_ID}"

  echo "==> Allowing CloudFront to read the bucket..."
  BUCKET_POLICY="$(mktemp)"
  cat > "${BUCKET_POLICY}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowCloudFrontOAC",
      "Effect": "Allow",
      "Principal": {"Service": "cloudfront.amazonaws.com"},
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::${FRONTEND_S3_BUCKET}/*",
      "Condition": {
        "StringEquals": {
          "AWS:SourceArn": "arn:aws:cloudfront::${ACCOUNT_ID}:distribution/${DISTRIBUTION_ID}"
        }
      }
    }
  ]
}
EOF
  aws s3api put-bucket-policy --bucket "${FRONTEND_S3_BUCKET}" \
    --policy "file://${BUCKET_POLICY}"
  rm -f "${BUCKET_POLICY}"
  echo "    Bucket policy set."
else
  echo "    Reusing distribution: ${DISTRIBUTION_ID}"
fi

DISTRIBUTION_DOMAIN="$(aws cloudfront get-distribution --id "${DISTRIBUTION_ID}" \
  --query Distribution.DomainName --output text)"
echo "    Domain: https://${DISTRIBUTION_DOMAIN}"

echo "==> Adding frontend deploy permissions to role '${DEPLOY_ROLE_NAME}'..."
FRONTEND_POLICY="$(mktemp)"
cat > "${FRONTEND_POLICY}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "FrontendS3Sync",
      "Effect": "Allow",
      "Action": [
        "s3:ListBucket",
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject"
      ],
      "Resource": [
        "arn:aws:s3:::${FRONTEND_S3_BUCKET}",
        "arn:aws:s3:::${FRONTEND_S3_BUCKET}/*"
      ]
    },
    {
      "Sid": "FrontendCloudFrontInvalidate",
      "Effect": "Allow",
      "Action": "cloudfront:CreateInvalidation",
      "Resource": "arn:aws:cloudfront::${ACCOUNT_ID}:distribution/${DISTRIBUTION_ID}"
    }
  ]
}
EOF
aws iam put-role-policy --role-name "${DEPLOY_ROLE_NAME}" \
  --policy-name frontend-deploy --policy-document "file://${FRONTEND_POLICY}"
rm -f "${FRONTEND_POLICY}"
echo "    Attached inline policy 'frontend-deploy'."

DEPLOY_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${DEPLOY_ROLE_NAME}"

cat <<EOF

Done. Next steps (see DEPLOY.md for details):

1. Deploy the backend first and copy its public URL.

2. In GitHub repo <org>/hr-assistant-frontend -> Settings -> Environments -> appsec,
   add these SECRETS:
     AWS_DEPLOY_ROLE_ARN        = ${DEPLOY_ROLE_ARN}
     FRONTEND_S3_BUCKET         = ${FRONTEND_S3_BUCKET}
     CLOUDFRONT_DISTRIBUTION_ID = ${DISTRIBUTION_ID}
     VITE_API_URL               = <backend public URL, e.g. https://xxxx:8000>

3. Back in the backend repo's dev environment, set the VARIABLE:
     CORS_ORIGINS               = https://${DISTRIBUTION_DOMAIN}

4. Push to main. The build job runs first; deploy runs only if it passes.

Site URL (after deploy): https://${DISTRIBUTION_DOMAIN}
EOF
