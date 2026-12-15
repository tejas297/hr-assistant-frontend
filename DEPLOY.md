# Frontend deploy guide

Local config lives in `.env` (copy from [`.env.example`](.env.example)).
Production config lives in GitHub environment secrets. CI/CD uses OIDC,
so no AWS keys are stored anywhere.

## One-time AWS setup

1. Log in: `aws sts get-caller-identity` must succeed (`ap-south-1`).
2. Run the backend `./infra/bootstrap.sh` first (creates the shared OIDC
   deploy role), then run `./infra/bootstrap.sh` here. It creates the S3
   bucket, CloudFront distribution, and deploy permissions, then prints
   the secret values.
3. Deploy the backend once and copy its public URL.
4. In GitHub repo Settings → Environments → `appsec`, add secrets:
   `AWS_DEPLOY_ROLE_ARN`, `FRONTEND_S3_BUCKET`,
   `CLOUDFRONT_DISTRIBUTION_ID`, `VITE_API_URL` (backend public URL).
5. Back in the backend repo's `dev` environment, set variable
   `CORS_ORIGINS` to the CloudFront URL and re-run the backend deploy.

## Deploy

Push to `main`. The `build` job runs lint + build first; the deploy job
rebuilds with `VITE_API_URL`, syncs `dist/` to S3, and invalidates
CloudFront. Pull requests run build only.

Site URL is printed by the bootstrap script.

## Local dev

`npm ci && npm run dev` (uses `VITE_API_URL` or `http://localhost:8000`).
