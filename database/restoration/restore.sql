\set ON_ERROR_STOP on
\set VERBOSITY terse
\if :{?apply}
\else
    \set apply false
\endif

BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';
SELECT pg_advisory_xact_lock(170291, 1);

CREATE SCHEMA IF NOT EXISTS gitinsight_analytics;
CREATE SCHEMA IF NOT EXISTS gitinsight_admin;
REVOKE ALL ON SCHEMA gitinsight_admin FROM PUBLIC, anon, authenticated, service_role;
CREATE TABLE IF NOT EXISTS gitinsight_admin.restoration_history (
    version text PRIMARY KEY,
    completed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
REVOKE ALL ON gitinsight_admin.restoration_history FROM PUBLIC, anon, authenticated, service_role;
INSERT INTO gitinsight_admin.restoration_history (version) VALUES ('schema-restoration-1');

LOCK TABLE
    gitinsight_auth.users, gitinsight_auth.job_match_jobs, gitinsight_auth.password_reset_tokens,
    gitinsight_auth.recruiter_notes, gitinsight_auth.saved_candidates, gitinsight_github.score_history,
    public.users, public.job_match_jobs, public.password_reset_tokens,
    public.recruiter_notes, public.saved_candidates, public.score_history
IN SHARE ROW EXCLUSIVE MODE;

CREATE TEMP TABLE approved_duplicates (
    public_id bigint PRIMARY KEY,
    canonical_id bigint UNIQUE NOT NULL,
    public_version xid NOT NULL,
    canonical_version xid NOT NULL,
    password_source text NOT NULL CHECK (password_source IN ('canonical', 'public'))
) ON COMMIT DROP;

CREATE TEMP TABLE approved_public_only_accounts (
    public_id bigint PRIMARY KEY,
    public_version xid NOT NULL
) ON COMMIT DROP;

-- Score ownership is based on JWT IDs and has no database FK to identify the source.
CREATE TEMP TABLE approved_public_score_owners (
    score_id bigint PRIMARY KEY,
    owner_id bigint NOT NULL,
    owner_source text NOT NULL CHECK (owner_source IN ('canonical', 'public')),
    score_version xid NOT NULL
) ON COMMIT DROP;

-- Supply an audited SQL file with INSERTs into the temporary decision tables.
\if :{?decisions}
    \i :decisions
\endif

CREATE TEMP TABLE user_map (
    public_id bigint PRIMARY KEY,
    canonical_id bigint UNIQUE NOT NULL
) ON COMMIT DROP;

DO $preflight$
DECLARE
    table_name text;
    source_table regclass;
    target_table regclass;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'users', 'recruiter_notes', 'saved_candidates', 'job_match_jobs', 'password_reset_tokens', 'score_history'
    ] LOOP
        source_table := format('public.%I', table_name)::regclass;
        target_table := format('%I.%I',
            CASE WHEN table_name = 'score_history' THEN 'gitinsight_github' ELSE 'gitinsight_auth' END,
            table_name)::regclass;
        -- A new source column must never be dropped silently.
        IF (
            SELECT array_agg(format('%s:%s', attname, format_type(atttypid, atttypmod)) ORDER BY attname)
            FROM pg_attribute WHERE attrelid = source_table AND attnum > 0 AND NOT attisdropped
        ) IS DISTINCT FROM (
            SELECT array_agg(format('%s:%s', attname, format_type(atttypid, atttypmod)) ORDER BY attname)
            FROM pg_attribute WHERE attrelid = target_table AND attnum > 0 AND NOT attisdropped
        ) THEN
            RAISE EXCEPTION 'Source and target layouts differ for %', table_name;
        END IF;
    END LOOP;

    IF EXISTS (
        SELECT 1 FROM pg_constraint k
        WHERE k.contype = 'f' AND k.confrelid IN (
            'public.users'::regclass, 'public.recruiter_notes'::regclass, 'public.saved_candidates'::regclass,
            'public.job_match_jobs'::regclass, 'public.password_reset_tokens'::regclass, 'public.score_history'::regclass
        ) AND NOT (
            k.confrelid = 'public.users'::regclass AND k.conrelid IN (
                'public.recruiter_notes'::regclass, 'public.saved_candidates'::regclass,
                'public.job_match_jobs'::regclass, 'public.password_reset_tokens'::regclass
            )
        )
    ) THEN
        RAISE EXCEPTION 'Unexpected foreign key references a public source; review its ID mapping';
    END IF;

    IF EXISTS (SELECT 1 FROM public.users GROUP BY lower(btrim(email)) HAVING count(*) > 1)
        OR EXISTS (SELECT 1 FROM gitinsight_auth.users GROUP BY lower(btrim(email)) HAVING count(*) > 1)
    THEN
        RAISE EXCEPTION 'Normalized email must be unique within each source schema';
    END IF;

    IF EXISTS (
        SELECT 1 FROM (
            SELECT p.id AS public_id, a.id AS canonical_id, p.xmin AS public_version, a.xmin AS canonical_version
            FROM public.users p JOIN gitinsight_auth.users a ON lower(btrim(p.email)) = lower(btrim(a.email))
        ) actual FULL JOIN approved_duplicates approved USING (public_id, canonical_id, public_version, canonical_version)
        WHERE actual.public_id IS NULL OR approved.public_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Duplicate account approvals are incomplete, stale or unexpected';
    END IF;

    IF EXISTS (
        SELECT 1 FROM (
            SELECT p.id AS public_id, p.xmin AS public_version
            FROM public.users p LEFT JOIN approved_duplicates d ON d.public_id = p.id
            WHERE d.public_id IS NULL
        ) actual FULL JOIN approved_public_only_accounts approved USING (public_id, public_version)
        WHERE actual.public_id IS NULL OR approved.public_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Public-only account approvals are incomplete, stale or unexpected';
    END IF;

    IF EXISTS (
        SELECT 1 FROM approved_duplicates d
        JOIN public.users p ON p.id = d.public_id JOIN gitinsight_auth.users a ON a.id = d.canonical_id
        WHERE p.github_id IS NOT NULL AND a.github_id IS NOT NULL AND p.github_id <> a.github_id
    ) THEN
        RAISE EXCEPTION 'Matching emails have incompatible GitHub IDs; resolve account ownership before retrying';
    END IF;

    IF EXISTS (
        SELECT 1 FROM gitinsight_github.score_history s
        WHERE s.owner_id IS NOT NULL AND (
            NOT EXISTS (SELECT 1 FROM gitinsight_auth.users a WHERE a.id = s.owner_id)
            OR EXISTS (
                SELECT 1 FROM public.users p JOIN gitinsight_auth.users a USING (id)
                WHERE p.id = s.owner_id AND lower(btrim(p.email)) <> lower(btrim(a.email))
            )
        )
    ) THEN
        RAISE EXCEPTION 'Canonical score owner is missing or ambiguous; review its provenance before retrying';
    END IF;

    IF EXISTS (
        SELECT 1 FROM (
            SELECT id AS score_id, owner_id, xmin AS score_version FROM public.score_history WHERE owner_id IS NOT NULL
        ) actual FULL JOIN approved_public_score_owners approved USING (score_id, owner_id, score_version)
        WHERE actual.score_id IS NULL OR approved.score_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Public score owner approvals are incomplete, stale or unexpected';
    END IF;

    IF EXISTS (
        SELECT 1 FROM gitinsight_auth.job_match_jobs WHERE status IN ('PENDING', 'QUEUED', 'RUNNING')
        UNION ALL
        SELECT 1 FROM public.job_match_jobs WHERE status IN ('PENDING', 'QUEUED', 'RUNNING')
    ) THEN
        RAISE EXCEPTION 'Drain or resolve active job match jobs before cutover';
    END IF;
END
$preflight$;

INSERT INTO user_map SELECT public_id, canonical_id FROM approved_duplicates;
INSERT INTO user_map
SELECT p.id, greatest(
    (SELECT coalesce(max(id), 0) FROM gitinsight_auth.users),
    (SELECT coalesce(max(id), 0) FROM public.users)
) + row_number() OVER (ORDER BY p.id)
FROM public.users p LEFT JOIN approved_duplicates d ON d.public_id = p.id
WHERE d.public_id IS NULL;

-- Retain original canonical credentials and full public rows for recovery.
CREATE TABLE gitinsight_admin.users_before_restoration AS
SELECT a.* FROM gitinsight_auth.users a JOIN approved_duplicates d ON d.canonical_id = a.id;
REVOKE ALL ON gitinsight_admin.users_before_restoration FROM PUBLIC, anon, authenticated, service_role;

UPDATE gitinsight_auth.users a
SET password = CASE WHEN d.password_source = 'public' THEN p.password ELSE a.password END,
    github_id = coalesce(a.github_id, p.github_id),
    github_username = CASE WHEN a.github_id IS NULL THEN p.github_username ELSE a.github_username END
FROM approved_duplicates d JOIN public.users p ON p.id = d.public_id
WHERE a.id = d.canonical_id
  AND ((d.password_source = 'public' AND a.password IS DISTINCT FROM p.password)
       OR (a.github_id IS NULL AND p.github_id IS NOT NULL));

INSERT INTO gitinsight_auth.users
    (id, avatar_url, created_at, email, enabled, github_id, github_username, name, password, role, updated_at)
SELECT m.canonical_id, p.avatar_url, p.created_at, p.email, p.enabled, p.github_id,
       p.github_username, p.name, p.password, p.role, p.updated_at
FROM public.users p JOIN user_map m ON m.public_id = p.id
LEFT JOIN approved_duplicates d ON d.public_id = p.id
WHERE d.public_id IS NULL;

DO $verify_users$
BEGIN
    IF EXISTS (SELECT 1 FROM gitinsight_auth.users WHERE github_id IS NOT NULL GROUP BY github_id HAVING count(*) > 1) THEN
        RAISE EXCEPTION 'A GitHub ID would belong to multiple canonical accounts';
    END IF;
    IF EXISTS (
        SELECT 1 FROM user_map m JOIN public.users p ON p.id = m.public_id
        LEFT JOIN gitinsight_auth.users a ON a.id = m.canonical_id
        LEFT JOIN approved_duplicates d ON d.public_id = p.id
        LEFT JOIN gitinsight_admin.users_before_restoration old ON old.id = a.id
        WHERE a.id IS NULL OR (
            d.public_id IS NULL AND (to_jsonb(a) - 'id') IS DISTINCT FROM (to_jsonb(p) - 'id')
        ) OR (
            d.public_id IS NOT NULL AND (
                (to_jsonb(a) - ARRAY['password','github_id','github_username'])
                    IS DISTINCT FROM (to_jsonb(old) - ARRAY['password','github_id','github_username'])
                OR a.password IS DISTINCT FROM CASE WHEN d.password_source = 'public' THEN p.password ELSE old.password END
                OR a.github_id IS DISTINCT FROM coalesce(old.github_id, p.github_id)
                OR a.github_username IS DISTINCT FROM CASE WHEN old.github_id IS NULL AND p.github_id IS NOT NULL
                    THEN p.github_username ELSE old.github_username END
            )
        )
    ) THEN
        RAISE EXCEPTION 'Canonical account verification failed';
    END IF;
END
$verify_users$;

CREATE TEMP TABLE score_owner_map ON COMMIT DROP AS
SELECT d.score_id,
       CASE WHEN d.owner_source = 'canonical' THEN a.id ELSE m.canonical_id END AS target_owner_id
FROM approved_public_score_owners d
LEFT JOIN gitinsight_auth.users a ON a.id = d.owner_id AND NOT EXISTS (
    SELECT 1 FROM user_map remap LEFT JOIN approved_duplicates duplicate USING (public_id)
    WHERE remap.canonical_id = a.id AND duplicate.public_id IS NULL
)
LEFT JOIN user_map m ON m.public_id = d.owner_id;

CREATE TABLE gitinsight_admin.restoration_dependent_map (
    source_table text NOT NULL,
    public_id bigint NOT NULL,
    canonical_id bigint NOT NULL,
    PRIMARY KEY (source_table, public_id)
);
REVOKE ALL ON gitinsight_admin.restoration_dependent_map FROM PUBLIC, anon, authenticated, service_role;

DO $copy$
DECLARE
    source_table regclass;
    target_table regclass;
    table_name text;
    owner_column text;
    owner_join text;
    mapped_owner text;
    expected bigint;
    inserted bigint;
    verified bigint;
    next_id bigint;
    seq regclass;
    seq_last bigint;
BEGIN
    IF EXISTS (SELECT 1 FROM score_owner_map WHERE target_owner_id IS NULL) THEN
        RAISE EXCEPTION 'Approved score provenance refers to a nonexistent source account';
    END IF;

    FOREACH table_name IN ARRAY ARRAY[
        'recruiter_notes', 'saved_candidates', 'job_match_jobs', 'password_reset_tokens', 'score_history'
    ] LOOP
        source_table := format('public.%I', table_name)::regclass;
        target_table := format('%I.%I',
            CASE WHEN table_name = 'score_history' THEN 'gitinsight_github' ELSE 'gitinsight_auth' END,
            table_name)::regclass;
        owner_column := CASE table_name WHEN 'score_history' THEN 'owner_id'
            WHEN 'password_reset_tokens' THEN 'user_id' ELSE 'recruiter_id' END;
        IF table_name = 'score_history' THEN
            owner_join := 'LEFT JOIN score_owner_map m ON m.score_id = p.id';
            mapped_owner := 'm.target_owner_id';
        ELSE
            owner_join := format('JOIN user_map m ON m.public_id = p.%I', owner_column);
            mapped_owner := 'm.canonical_id';
        END IF;

        EXECUTE format('SELECT count(*) FROM %s', source_table) INTO expected;
        -- Allocate fresh IDs for source rows. Any other unique-key conflict aborts
        -- the whole transaction, pending a reviewed reconciliation of the rows.
        EXECUTE format(
            'WITH payloads AS (
                 SELECT p.id AS public_id, to_jsonb(p) || jsonb_build_object(
                      ''id'', (SELECT coalesce(max(id), 0) FROM %s) + row_number() OVER (ORDER BY p.id),
                      %L, %s) AS payload
                 FROM %s p %s
             ), copied AS (
                 INSERT INTO %s OVERRIDING SYSTEM VALUE
                 SELECT (jsonb_populate_record(NULL::%s, payload)).* FROM payloads
                 RETURNING *
             ), mapped AS (
                 INSERT INTO gitinsight_admin.restoration_dependent_map
                 SELECT %L, payloads.public_id, copied.id
                 FROM copied JOIN payloads ON copied.id = (payloads.payload->>''id'')::bigint
                 WHERE to_jsonb(copied) = payloads.payload
                 RETURNING 1
             )
             SELECT (SELECT count(*) FROM copied), (SELECT count(*) FROM mapped)',
            target_table, owner_column, mapped_owner, source_table, owner_join, target_table, target_table, table_name
        ) INTO inserted, verified;
        IF inserted <> expected OR verified <> expected THEN
            RAISE EXCEPTION 'Dependent row count or payload verification failed for %', table_name;
        END IF;
    END LOOP;

    FOREACH target_table IN ARRAY ARRAY[
        'gitinsight_auth.users'::regclass, 'gitinsight_auth.recruiter_notes'::regclass,
        'gitinsight_auth.saved_candidates'::regclass, 'gitinsight_auth.job_match_jobs'::regclass,
        'gitinsight_auth.password_reset_tokens'::regclass, 'gitinsight_github.score_history'::regclass
    ] LOOP
        seq := pg_get_serial_sequence(target_table::text, 'id')::regclass;
        IF seq IS NULL THEN
            RAISE EXCEPTION 'Missing owned ID sequence for %', target_table;
        END IF;
        EXECUTE format('SELECT coalesce(max(id), 0) + 1 FROM %s', target_table) INTO next_id;
        EXECUTE format('SELECT CASE WHEN is_called THEN last_value + 1 ELSE last_value END FROM %s', seq) INTO seq_last;
        -- RESTART is transactional. setval would survive a rollback.
        EXECUTE format('ALTER SEQUENCE %s RESTART WITH %s', seq, greatest(next_id, seq_last));
    END LOOP;
END
$copy$;

CREATE TABLE gitinsight_admin.restoration_user_map AS SELECT * FROM user_map;
REVOKE ALL ON gitinsight_admin.restoration_user_map FROM PUBLIC, anon, authenticated, service_role;

\ir lock-down-public.sql

SELECT count(*) AS mapped_public_accounts FROM user_map;
SELECT count(*) AS canonical_accounts FROM gitinsight_auth.users;

\if :apply
    COMMIT;
\else
    ROLLBACK;
\endif
