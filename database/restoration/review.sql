\set ON_ERROR_STOP on
BEGIN READ ONLY;

-- Keep this result in the restricted change record. No email or credential values.
SELECT p.id AS public_id, a.id AS canonical_id, p.xmin AS public_version, a.xmin AS canonical_version,
       p.password IS DISTINCT FROM a.password AS password_differs,
       p.github_id IS DISTINCT FROM a.github_id AS github_link_differs,
       p.role IS DISTINCT FROM a.role OR p.enabled IS DISTINCT FROM a.enabled AS access_differs
FROM public.users p JOIN gitinsight_auth.users a ON lower(btrim(p.email)) = lower(btrim(a.email))
ORDER BY p.id;

SELECT p.id AS public_id, p.xmin AS public_version, p.role, p.enabled,
       p.github_id IS NOT NULL AS has_github_link
FROM public.users p LEFT JOIN gitinsight_auth.users a ON lower(btrim(p.email)) = lower(btrim(a.email))
WHERE a.id IS NULL ORDER BY p.id;

SELECT id AS score_id, owner_id, xmin AS score_version
FROM public.score_history WHERE owner_id IS NOT NULL ORDER BY id;

SELECT 'users' AS table_name, (SELECT count(*) FROM public.users) AS public_count,
       (SELECT count(*) FROM gitinsight_auth.users) AS canonical_count
UNION ALL SELECT 'job_match_jobs', (SELECT count(*) FROM public.job_match_jobs), (SELECT count(*) FROM gitinsight_auth.job_match_jobs)
UNION ALL SELECT 'recruiter_notes', (SELECT count(*) FROM public.recruiter_notes), (SELECT count(*) FROM gitinsight_auth.recruiter_notes)
UNION ALL SELECT 'saved_candidates', (SELECT count(*) FROM public.saved_candidates), (SELECT count(*) FROM gitinsight_auth.saved_candidates)
UNION ALL SELECT 'password_reset_tokens', (SELECT count(*) FROM public.password_reset_tokens), (SELECT count(*) FROM gitinsight_auth.password_reset_tokens)
UNION ALL SELECT 'score_history', (SELECT count(*) FROM public.score_history), (SELECT count(*) FROM gitinsight_github.score_history);

SELECT n.nspname AS schema_name, c.relname AS table_name, c.relrowsecurity AS rls_enabled,
       r.role_name, has_any_column_privilege(r.role_name, c.oid, 'SELECT, INSERT, UPDATE, REFERENCES')
           OR has_table_privilege(r.role_name, c.oid, 'DELETE, TRUNCATE, TRIGGER') AS has_table_or_column_access
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
CROSS JOIN (VALUES ('anon'), ('authenticated'), ('service_role')) r(role_name)
WHERE n.nspname IN ('public', 'gitinsight_auth', 'gitinsight_github')
  AND c.relname IN ('users', 'job_match_jobs', 'recruiter_notes', 'saved_candidates', 'password_reset_tokens', 'score_history')
ORDER BY 1, 2, 4;

SELECT count(*) AS scores_with_missing_owner
FROM gitinsight_github.score_history s
WHERE s.owner_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM gitinsight_auth.users a WHERE a.id = s.owner_id);

ROLLBACK;
