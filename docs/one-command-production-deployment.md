# One-Command Production Bootstrap

This repository provides one auditable production bootstrap script. It can validate the host, deploy the production Compose stack, verify HTTPS, create an initial PostgreSQL backup, and install the daily backup timer.

It deliberately does **not** enable TESTNET adapters, unlock real trading, open an order window, or submit an order. A successful infrastructure deployment is not authorization to trade.

## 1. Prepare the production environment file

Keep production secrets outside the repository and restrict the file to the root user:

```bash
cd /srv/trading/crypto-copy-trading-platform
sudo install -d -m 0700 /etc/crypto-copy-trading
sudo install -m 0600 .env.prod.example /etc/crypto-copy-trading/.env.prod
sudoedit /etc/crypto-copy-trading/.env.prod
```

Replace every placeholder. In particular, confirm:

- `ENVIRONMENT=production`
- `PUBLIC_DOMAIN` resolves to this server
- `NEXT_PUBLIC_API_BASE_URL=https://<PUBLIC_DOMAIN>`
- `TRADING_DATA_ROOT` points to a stable ext4/XFS filesystem
- `POSTGRES_BACKUP_DIR=<TRADING_DATA_ROOT>/backups`
- database and application secrets are unique random values
- `TESTNET_ADAPTERS_ENABLED=false`

If the PostgreSQL password contains URL-reserved characters, percent-encode it in `DATABASE_URL` while keeping the unencoded password in `POSTGRES_PASSWORD`.

## 2. Run the safe preflight

This command only checks prerequisites and prints the resolved deployment boundary. It does not start or stop containers:

```bash
sudo bash scripts/deploy/production_bootstrap.sh \
  --env-file /etc/crypto-copy-trading/.env.prod \
  --storage-root /mnt/trading-data \
  --min-free-gb 20
```

Review every line. Fix all reported errors before continuing.

## 3. Deploy with one command

After the preflight passes and DNS, ports 80/443, storage, secrets, and backups have been reviewed, run:

```bash
sudo bash scripts/deploy/production_bootstrap.sh \
  --env-file /etc/crypto-copy-trading/.env.prod \
  --storage-root /mnt/trading-data \
  --min-free-gb 20 \
  --deploy
```

The deployment command:

1. Repeats every preflight check.
2. Uses the isolated Compose project name `trading-prod`.
3. Creates persistent directories under the selected storage root.
4. Starts PostgreSQL, Redis, backend, frontend, and Caddy.
5. Waits for required container health checks.
6. Verifies `https://<PUBLIC_DOMAIN>/api/v1/health`.
7. Creates and validates the first PostgreSQL plain-text backup.
8. Installs and enables `crypto-trading-postgres-backup.timer`.

The command starts only the core PostgreSQL, Redis, backend, frontend, and Caddy services. Optional Prometheus and Grafana profiles remain off until they are configured and started separately.

Use `--skip-backup-timer` only when a separately verified backup scheduler already exists.

## 4. Post-deployment verification

```bash
sudo docker compose -p trading-prod \
  --env-file /etc/crypto-copy-trading/.env.prod \
  -f docker-compose.prod.yml \
  -f docker-compose.prod.storage.yml ps

sudo systemctl status crypto-trading-postgres-backup.timer --no-pager
curl -fsS https://your-domain.example/api/v1/health
```

Then complete `docs/production-preflight-checklist.md`, `docs/production-readiness-checklist.md`, the restore drill, alert delivery checks, and the separately approved real-trading release procedure.

## Safety behavior

The script exits before deployment when secrets are placeholders, the environment file permissions are too broad, free disk space is below the threshold, HTTPS configuration is inconsistent, storage paths are unsafe, Compose validation fails, or TESTNET adapters are enabled.

It never enables live trading, changes an exchange account's trading flag, submits an order, or starts optional monitoring profiles automatically.

It never runs `docker system prune`, `docker volume prune`, `docker network prune`, or `docker compose down -v`.
