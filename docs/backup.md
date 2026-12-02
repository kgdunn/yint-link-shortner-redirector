# Backups

`bin/backup-yint.sh` runs nightly at 23:35 UTC as `deploy` and copies yint.org to the
`kgd-backups` S3 bucket (eu-central-1), next to the openmv and literature backups:

```
s3://kgd-backups/yint/
├── db/daily/    db_yint-YYYY-MM-DD.sql.gz   (15 newest kept)
├── db/monthly/  db_yint-YYYY-MM.sql.gz      (12 newest kept)
├── db/yearly/   db_yint-YYYY.sql.gz         (all kept)
└── static/      mirror of ./static, without deletions (admin/ skipped)
```

The database dump is the links and their visit statistics. `static/` holds the PDFs, videos and
other files the links point to; it is the part that cannot be recreated.

## One-time setup

### AWS: a user that can only touch `yint/`

1. IAM → Users → Create user `yint-backup`. Leave console access off.
2. On its Permissions tab: Add permissions → Create inline policy → JSON, paste, and name it
   `yint-backup-policy`:

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       {
         "Effect": "Allow",
         "Action": "s3:ListBucket",
         "Resource": "arn:aws:s3:::kgd-backups",
         "Condition": { "StringLike": { "s3:prefix": ["yint", "yint/*"] } }
       },
       {
         "Effect": "Allow",
         "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
         "Resource": "arn:aws:s3:::kgd-backups/yint/*"
       }
     ]
   }
   ```
3. Security credentials → Create access key → "Application running outside AWS". Copy both
   values; the secret is shown once.

### Hetzner

The keys go in `.env.backup`, not `.env`: `.env` is passed into both containers, and the web app
has no reason to hold backup credentials.

```bash
cd /home/deploy/yint && git pull
nano .env.backup
```

```dotenv
AWS_ACCESS_KEY_ID=AKIA...
AWS_SECRET_ACCESS_KEY=...
AWS_DEFAULT_REGION=eu-central-1
BACKUP_S3_BUCKET=kgd-backups
BACKUP_S3_PREFIX=yint
```

```bash
chmod 600 .env.backup
bin/backup-yint.sh            # first run uploads all of static/, then only changes
crontab -e                    # add the line below
```

```
35 23 * * *  /home/deploy/yint/bin/backup-yint.sh >> /home/deploy/yint/backup.log 2>&1
```

## Restore

Database (the dump drops and recreates each table, so it loads into the running database):

```bash
cd /home/deploy/yint && set -a && source .env && source .env.backup && set +a
aws s3 ls s3://kgd-backups/yint/db/daily/
aws s3 cp s3://kgd-backups/yint/db/daily/db_yint-YYYY-MM-DD.sql.gz - | gunzip \
  | docker compose -f docker-compose.prod.yml exec -T yint-postgres \
    psql -q -U "$POSTGRES_USER" -d "$POSTGRES_DB"
```

Files:

```bash
aws s3 sync s3://kgd-backups/yint/static/ static/
```
