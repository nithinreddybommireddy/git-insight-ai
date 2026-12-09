# GitInsight AI database restoration

Production execution requires explicit approval. The recovery scripts are outside the Flyway locations and run only through an operator's PostgreSQL session. Keep the Render services on their existing Singapore free plans and the database on the existing Supabase project.

## Repository audit

| Service | Production schema | Persistent data |
| --- | --- | --- |
| Auth | `gitinsight_auth` | Users, password-reset tokens, recruiter notes, saved candidates, job-match jobs |
| GitHub | `gitinsight_github` | Score history |
| Analytics | `gitinsight_analytics` | No persistent entities |

The four Auth dependent tables have foreign keys to their own schema's `users` table. Score ownership is a user ID from a GitInsight JWT and has no database FK. Canonical user and dependent IDs use owned sequences.

The three services use `SPRING_DATASOURCE_*`. At audit time Hibernate was configured with `ddl-auto: update` and no default schema. The five Auth mappings and GitHub score-history mapping were unqualified. The Render Dockerfiles build the existing Maven reactor and launch the service jars without schema flags. Render showed `Dockerfile.auth`, `Dockerfile.github`, and `Dockerfile.analytics` in use on `main`, with automatic deployment enabled. A JDBC URL without a service schema can therefore explain creation in the default search path. The live URL values and prior connection settings were outside the audit. The catalog demonstrates schema drift without establishing the exact URL change that caused it.

Compose and `docker/postgres-init.sql` identify Analytics as `gitinsight_analytics`. The live schema exists and the code has no persistent Analytics entities. Local Compose historically uses separate physical databases and their `public` schemas. It retains that layout explicitly so local volumes remain visible. Use the service-specific `*_DATABASE_SCHEMA` override on Compose only when intentionally targeting another layout, and disable the local Flyway switches for any external database.

### Supabase findings

`lock-down-public.sql` enables RLS and removes API table, column, and sequence privileges on only the six affected objects. It verifies effective privileges, including inherited grants, and aborts on residual access. It has no client policies. Spring Auth uses JDBC, BCrypt, and GitInsight JWTs. It should use dedicated database login roles with private schema grants. The frontend communicates through the Spring API, so these tables do not need Supabase Data API access. Review the Data API exposed schema list, exposed views/RPCs and Security Advisor after cutover. Preserve unrelated Supabase objects and grants. The containment script can be applied independently before cutover if separately approved and the current JDBC role's necessary privileges are verified.

If incident review identifies exposure of password hashes, treat them as potentially copied. Review available Data API logs under restricted access and coordinate password resets for affected accounts. If an affected reset or job-execution token could still be usable, invalidate it through an approved application or incident procedure. Never put evidence containing secret values or account identity details into GitHub, chat, or terminal output.

## Before the maintenance window

- [ ] Review this PR and approve the data migration, duplicate decisions, JDBC role changes, deployment, and JWT signing key rotation. Disable automatic deploys on affected Render services before merging, or arrange an equivalent deployment gate so the application cannot switch schemas independently of the migration.
- [ ] Use an administrative PostgreSQL service definition such as `PGSERVICE=gitinsight-maintenance`, with approved TLS settings and credentials stored through the normal secret mechanism. Use the direct Supabase database endpoint where available or a session pooler endpoint that supports the required database session behavior. Store JDBC URLs, passwords, and backups outside the repo.
- [ ] Create an encrypted, access-controlled custom-format backup using `pg_dump --format=custom --file=/secure/path/gitinsight-before.dump --schema=public --schema=gitinsight_auth --schema=gitinsight_github --schema=gitinsight_analytics` with the approved service definition. Capture role memberships, relevant privileges, exposed-schema settings, the current Render deployment IDs, and the currently used JDBC role in the restricted change record. If a schema depends on extensions or managed roles, prepare those dependencies for the restore rehearsal. Restore with `pg_restore --exit-on-error --single-transaction --dbname=<isolated-database> /secure/path/gitinsight-before.dump` using an isolated, matching PostgreSQL environment and confirm row counts, FKs, ownership, and permissions. The dump contains credential material. Restrict access and retention.
- [ ] Rehearse the full migration and app startup on the isolated restore. Run `database/restoration/test/run.sh` for the synthetic PostgreSQL 17 regression and run `./mvnw -pl auth-service,github-service,analytics-service -am test`. Confirm that the current private tables match the Flyway V1 definitions before baselining and verify no other app relies on public or Supabase REST access to these tables.
- [ ] Stage three independent login roles named `gitinsight_auth_app`, `gitinsight_github_app`, and `gitinsight_analytics_app`. Use the normal Supabase administrator to create each with `CREATE ROLE <name> LOGIN` and set its password using the secure `psql` prompt `\password <name>`. Keep the roles non-owner, non-superuser, without role memberships or BYPASSRLS. Review session-pooler username formatting and test authentication for each role. Use `runtime-grants.sql` after the schemas exist. Its explicit grants cover app operations including deleting/resetting password-reset token rows.
- [ ] Place the gateway and writers in maintenance and block direct-service traffic as applicable. Drain queued and running job matches and stop writers and old DB connection pools before executing. Freeze writes and take the final pre-cutover backup using the prior procedure. Allow access only to designated testers until verification passes.

## Account and score decisions

Run `psql -X -f database/restoration/review.sql` with the maintenance connection. It outputs counts, permission flags, and the IDs/row versions required for decisions. Store these in the restricted change record. Compare each account pair with its owner or an authorized reviewer and approve the desired login hash without reading or exporting hashes. Independently confirm each public-only registration, including its role, enabled status, and OAuth association, and consider verified records from the incident review. Canonical ID, role, and enabled state are retained. Review access discrepancies explicitly, especially for disabled and privileged accounts. Any account access changes need separate authorization. Credentials that are no longer active remain preserved in the restricted backup, the original public rows, and the private canonical before-image as applicable. The migrated account accepts only the selected password. Use the existing reset flow if a verified owner needs to select a new password.

Supply a restricted SQL file containing literal reviewed values, using the following shapes. Generate independent decisions against each database, since logical restores assign new row versions.

```sql
INSERT INTO approved_duplicates
    (public_id, canonical_id, public_version, canonical_version, password_source)
VALUES (<public_id>, <canonical_id>, '<public_xmin>', '<canonical_xmin>', '<canonical_or_public>');

-- Required for every public-only account.
INSERT INTO approved_public_only_accounts (public_id, public_version)
VALUES (<public_id>, '<public_xmin>');

-- Required for every source score with a non-null owner, if any appear.
INSERT INTO approved_public_score_owners (score_id, owner_id, owner_source, score_version)
VALUES (<score_id>, <source_owner_id>, '<canonical_or_public>', '<score_xmin>');
```

The script rejects stale, missing, and extra decisions and checks source and target table layouts before copying. It copies public-only accounts with new IDs, preserves canonical IDs, and preserves compatible OAuth links. Conflicting non-null OAuth links, duplicate canonical GitHub IDs, ambiguous canonical score ownership, and dependent natural-key conflicts abort the transaction so reviewers can resolve them without loss. Public scores with a non-null owner require reviewed provenance because either Auth schema could have issued the ID. Public NULL score owners remain NULL. PostgreSQL keeps the dependent FKs in place, and the migration verifies dependent row counts and payloads before commit. Identity sequences advance transactionally to at least the next free ID while preserving a higher existing sequence position.

## Cutover and verification

1. With writers stopped and the final backup verified, run `psql -X -v decisions=/secure/path/approved-decisions.sql -f database/restoration/restore.sql` on the isolated restore. The default is a full transaction rollback. Use decisions derived from that target.
2. With explicit production approval, run the same file against production with `-v apply=true` and the production decisions. The restricted `gitinsight_admin.restoration_history` records successful execution and prevents a second copy. `restoration_user_map`, `restoration_dependent_map`, and `users_before_restoration` remain private and require the same retention controls as the backup.
3. Provision the grants using `psql -X -f database/restoration/runtime-grants.sql`. Run `review.sql` again. Compare counts against the final snapshot. Expected canonical users equal the prior canonical count plus approved public-only accounts. Expected canonical dependent counts equal the sum of the two source counts per table. Expect zero missing non-null score owners, all six public copies still present, RLS enabled on all six, and no effective API table or column grants. Rerun the Security Advisor. Confirm the three JDBC roles have access only to their intended application schemas and cannot access the private migration archive. Where safe, test denial using a metadata-only query or a zero-row query under the relevant database role.
4. Baseline Flyway at version 1 separately in the existing Auth and GitHub schemas before using Flyway to manage subsequent schema changes. Use a separate maintenance/migration owner, the matching service's migration directory, and explicit `-defaultSchema=<schema> -schemas=<schema> -baselineVersion=1`. Run `baseline` only after confirming the target is the reviewed existing schema, followed by `validate`. On a fresh database run `migrate` instead of `baseline`. Future versions go in the owning service's `src/main/resources/db/migration` and run through reviewed maintenance with `migrate`. Production app startup uses validation and has Flyway disabled. Analytics has no tables to baseline.
5. After approval, update Render JDBC settings for the three services to use their dedicated PostgreSQL roles, the existing Supabase database and TLS, and explicitly set `currentSchema=gitinsight_auth`, `currentSchema=gitinsight_github`, or `currentSchema=gitinsight_analytics` in the corresponding JDBC URL. Use `&` if the URL already contains a parameter. Verify no Spring overrides direct Hibernate or Hikari to another schema and that production Flyway stays disabled. Use a session-capable connection and keep pool sizes within the current Supabase limit. Keep service plans, region, Gemini, internal API, Redis, and OAuth configuration in place.
6. Rotate the shared `JWT_SECRET` in Auth, GitHub, and API Gateway during the same maintenance window. Access and refresh tokens use numeric IDs. A pre-migration token could otherwise address a different canonical user after cutover. Require fresh login. Do not restore the old signing key during rollback. Deploy the reviewed commit on Render and validate the current schema using each runtime connection.
7. Before reopening traffic, smoke-test original and public-only logins, the reviewed duplicate login decision, a password reset with a test account, GitHub OAuth, recruiter notes, saved candidates, completed job results, report ownership, and a Gemini-backed request. Confirm a pre-cutover JWT fails. Test new writes with disposable test accounts and confirm they reach the canonical schemas. Keep the public copies quarantined. Re-enable automatic deploys only after verification and record the successful commit and backup location.

## Rollback

A failure before commit rolls back the data, grants, security changes and sequence restarts. A completed rehearsal rolls back the same changes. Keep the write freeze while reviewing the failure and rerun only after verifying the approved decisions and database shape.

After commit, keep the private schemas and RLS containment in place during an application-only rollback. Redeploy the reviewed previous image with the same scoped JDBC roles and service-specific `currentSchema` parameters, with Hibernate DDL explicitly set to validate. Keep the new signing key on every verifier. Smoke-test in maintenance before reopening traffic.

If the database itself needs recovery, freeze writes and take a fresh encrypted dump first. Restore the pre-cutover backup to an isolated database, verify it, and reconcile any writes made since cutover using the private ID maps and both backups. If applications must be repointed, cut over only to a reviewed recovered database with reconciled accounts, private schemas, and verified privileges. Retain both production copies and backups. Avoid restoring over an active database or reverting to exposed public tables. The rollback preserves the production tables and their quarantined sources.
