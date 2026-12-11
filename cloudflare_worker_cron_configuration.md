name = "naughty-flamingo-api"
main = "worker.js"
compatibility_date = "2026-12-01"

[vars]
ALLOWED_ORIGIN = "https://thenaughtyflamingo.co"

# Private Cloudflare R2 Bucket for Public & Encrypted Private Vault Media
[[r2_buckets]]
binding = "MEDIA_BUCKET"
bucket_name = "naughty-flamingo-media"

# Daily 02:00 UTC Cron Job for 90-Day Inactive Free Profile Cleanup & Email Notice
[triggers]
crons = ["0 2 * * *"]