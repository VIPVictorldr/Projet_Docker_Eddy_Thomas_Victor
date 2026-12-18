# 📜 Contrat d'interface — v1

> Source de vérité partagée par l'API, le worker, la plateforme et la CI.
> À remplir **ensemble** en séquence 0, puis à valider dans l'issue « Contrat d'interface v1 »
> (template `📜 Contrat d'interface`). Toute modification ultérieure passe par une PR relue
> par les rôles concernés.
>
> Validé par : API ☐ · Worker ☐ · Plateforme ☐ · CI & Ops ☐

## Ressources AWS (Floci)

| Élément | Valeur |
|---|---|
| Endpoint (dans le réseau Docker) | `http://floci:4566` |
| Région | `us-east-1` |
| Bucket S3 | `uploads` |
| Queue SQS | `jobs` |
| Dead-letter queue | `jobs-dlq`, `maxReceiveCount=3` (RedrivePolicy posée sur `jobs`) |
| Table DynamoDB | `results`, clé de partition `job_id` (type `S`), mode `PAY_PER_REQUEST` |
| Clé S3 d'un fichier | `<job_id>/<filename>` (`filename` passé dans `secure_filename`, `fichier` si vide) |

Les ressources sont créées par `infra/init/init-aws.sh` (service `init`), de façon **idempotente**.
L'API et le worker ne créent jamais de ressource : ils attendent qu'elles existent.

## Message SQS (JSON, publié par l'API)

Publié dans `jobs` **après** l'écriture S3 et l'item `PENDING`. Corps du message = JSON UTF-8 :

```json
{
  "job_id": "3f2b8c1e-5d4a-4f6b-9a7e-2c1d0e9f8a7b",
  "bucket": "uploads",
  "key": "3f2b8c1e-5d4a-4f6b-9a7e-2c1d0e9f8a7b/rapport.txt",
  "filename": "rapport.txt",
  "submitted_at": "2026-12-18T10:00:00.000000+00:00"
}
```

| Champ | Type | Obligatoire | Remarque |
|---|---|---|---|
| `job_id` | string | oui | UUID v4 (36 caractères) généré par l'API |
| `bucket` | string | oui | nom du bucket S3 (`uploads`) |
| `key` | string | oui | clé S3 de l'objet, `<job_id>/<filename>` |
| `filename` | string | non | nom du fichier ; à défaut, le worker prend la fin de `key` |
| `submitted_at` | string | oui | date ISO 8601 UTC de l'upload |

## Item DynamoDB (`results`)

| Attribut | Type | Écrit par | Remarque |
|---|---|---|---|
| `job_id` | S | API | clé de partition |
| `status` | S | API puis worker | valeurs possibles : `PENDING` (API), `DONE` ou `FAILED` (worker) |
| `filename` | S | API puis worker | nom du fichier déposé |
| `submitted_at` | S | API | date ISO 8601 UTC de l'upload |
| `lines` | N | worker (`DONE`) | nombre de lignes (`str.splitlines`) |
| `words` | N | worker (`DONE`) | nombre de mots (`str.split`) |
| `bytes` | N | worker (`DONE`) | taille du fichier en octets |
| `sha256` | S | worker (`DONE`) | empreinte SHA-256 hexadécimale (64 caractères, minuscules) |
| `processed_at` | S | worker (`DONE` / `FAILED`) | date ISO 8601 UTC du traitement |
| `error` | S | worker (`FAILED`) | message lisible, contient « introuvable » si l'objet S3 est absent |

Le worker réécrit l'item **complet** (`put_item`) : il reprend `job_id`, `filename` et `submitted_at`.
Le contenu est décodé en UTF-8 avec `errors="replace"` : un fichier binaire ne fait jamais planter le worker.

## API HTTP (port 8000)

| Route | Requête | Réponses |
|---|---|---|
| `POST /upload` | `multipart/form-data`, champ `file` (10 Mo max) | `202 {"job_id": "<uuid>"}` · `400 {"error": "..."}` si `file` manque · `413` si fichier trop gros |
| `GET /status/<job_id>` | — | `200` avec l'item DynamoDB en JSON (nombres en entiers) · `404 {"error": "..."}` si job inconnu |
| `GET /healthz` | — | `200 {"status": "ok", "version": "<APP_VERSION>"}` si Floci répond (`head_bucket` sur `uploads`) · `503 {"status": "error"}` sinon |
| `GET /metrics` | — | `200`, format texte Prometheus |

Ordre des écritures de `POST /upload` : **① S3 `put_object` → ② DynamoDB `put_item` PENDING → ③ SQS `send_message`**, puis `202`.

## Gestion des erreurs du worker

| Cas | Décision |
|---|---|
| Succès | item `status=DONE` avec les stats, `delete_message`, `jobs_processed_total` +1 |
| Fichier S3 absent (`NoSuchKey`) | erreur définitive : item `status=FAILED` + `error`, `delete_message`, `jobs_failed_total` +1 |
| Message illisible (JSON invalide, champ manquant) | erreur passagère : pas de suppression, `change_message_visibility(VisibilityTimeout=0)`, `jobs_failed_total` +1 ; après 3 réceptions SQS le déplace dans `jobs-dlq` |

Le worker ne doit **jamais** planter à cause d'un message. Réception : long polling
`WaitTimeSeconds=10`, `MaxNumberOfMessages=5`. Sur `SIGTERM`, il finit le message en cours et s'arrête (< 15 s).

## Métriques Prometheus

| Service | Port | Métriques |
|---|---|---|
| API | `8000` (`/metrics`) | `uploads_total` (Counter) · `http_requests_total{route, code}` (Counter, `route` = règle Flask ou `unknown`) · `upload_bytes` (Histogram, buckets de 100 o à 10 Mo) |
| Worker | `9100` (`/metrics`) | `jobs_processed_total` (Counter) · `jobs_failed_total` (Counter) · `job_processing_seconds` (Histogram) |

Jobs Prometheus : `api` → `api:8000`, `worker` → `worker:9100` en compose ; `tasks.api:8000` et `tasks.worker:9100` en Swarm.

## Configuration commune

| Variable | Défaut |
|---|---|
| `AWS_ENDPOINT_URL` | `http://floci:4566` |
| `AWS_DEFAULT_REGION` | `us-east-1` |
| `AWS_ACCESS_KEY_ID` | `test` (compose uniquement ; Docker secret en Swarm) |
| `AWS_SECRET_ACCESS_KEY` | `test` (compose uniquement ; Docker secret en Swarm) |
| `BUCKET_NAME` | `uploads` |
| `QUEUE_NAME` | `jobs` (la DLQ s'appelle `${QUEUE_NAME}-dlq`) |
| `TABLE_NAME` | `results` |
| `APP_VERSION` | `dev` (API, injecté au build par `ARG APP_VERSION`, renvoyé par `/healthz`) |
| `METRICS_PORT` | `9100` (worker) |
| `SECRETS_DIR` | `/run/secrets` |

**Secrets** : deux Docker secrets, `aws_access_key_id` et `aws_secret_access_key`, consommés par `init`,
`api` et `worker` en Swarm et lus dans `/run/secrets/<nom>`. S'ils sont absents (mode compose),
chaque service se replie sur les variables d'environnement `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`.

**Conteneurs** : `api` et `worker` tournent avec l'utilisateur `10001`, `cap_drop: [ALL]`,
`read_only: true` (+ `tmpfs: /tmp`) et `no-new-privileges`.
