DO $$
BEGIN
    IF (SELECT count(*) FROM public.users) <> 3
       OR (SELECT count(*) FROM gitinsight_auth.users) <> 4
       OR NOT EXISTS (SELECT 1 FROM gitinsight_auth.users
                     WHERE id = 1 AND password = 'fixture-recent-one' AND role = 'RECRUITER'
                     AND enabled AND github_id = 502 AND github_username = 'fixture-first')
       OR NOT EXISTS (SELECT 1 FROM gitinsight_auth.users
                     WHERE id = 2 AND password = 'fixture-old-two' AND role = 'USER' AND NOT enabled)
       OR NOT EXISTS (SELECT 1 FROM gitinsight_auth.users
                     WHERE id = 4 AND password = 'fixture-new' AND github_id = 501)
       OR NOT EXISTS (SELECT 1 FROM gitinsight_admin.users_before_restoration
                     WHERE id = 1 AND password = 'fixture-old-one')
    THEN
        RAISE EXCEPTION 'Account reconciliation failed';
    END IF;

    IF (SELECT count(*) FROM gitinsight_auth.recruiter_notes) <> 2
       OR NOT EXISTS (SELECT 1 FROM gitinsight_auth.recruiter_notes WHERE id = 2 AND recruiter_id = 1 AND content = 'recent note')
       OR NOT EXISTS (SELECT 1 FROM gitinsight_auth.saved_candidates WHERE recruiter_id = 1 AND bookmarked)
       OR NOT EXISTS (SELECT 1 FROM gitinsight_auth.job_match_jobs WHERE recruiter_id = 1 AND result_json::jsonb = '{"fixture":true}')
       OR NOT EXISTS (SELECT 1 FROM gitinsight_auth.password_reset_tokens WHERE user_id = 4 AND used)
       OR (SELECT count(*) FROM gitinsight_github.score_history) <> 3
       OR NOT EXISTS (SELECT 1 FROM gitinsight_github.score_history WHERE username = 'new-owner' AND owner_id = 4)
       OR NOT EXISTS (SELECT 1 FROM gitinsight_github.score_history WHERE username = 'canonical-owner' AND owner_id = 2)
       OR NOT EXISTS (SELECT 1 FROM gitinsight_github.score_history WHERE username = 'legacy' AND owner_id IS NULL)
    THEN
        RAISE EXCEPTION 'Dependent records or ownership were lost';
    END IF;

    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.users'::regclass)
       OR has_table_privilege('anon', 'public.users', 'SELECT')
       OR has_column_privilege('service_role', 'public.users', 'password', 'SELECT')
       OR has_sequence_privilege('service_role', 'public.users_id_seq', 'UPDATE')
       OR has_schema_privilege('authenticated', 'gitinsight_admin', 'USAGE')
       OR has_table_privilege('gitinsight_github_app', 'gitinsight_auth.users', 'SELECT')
    THEN
        RAISE EXCEPTION 'API or cross-service access was retained';
    END IF;
END
$$;

BEGIN;
SET LOCAL ROLE gitinsight_auth_app;
DO $$
DECLARE
    new_id bigint;
BEGIN
    INSERT INTO gitinsight_auth.users (email, password, role, enabled, name, created_at)
    VALUES ('sequence@example.test', 'fixture', 'USER', true, 'Sequence', now())
    RETURNING id INTO new_id;
    IF new_id <> 5 THEN
        RAISE EXCEPTION 'User identity did not advance';
    END IF;
    INSERT INTO gitinsight_auth.recruiter_notes (recruiter_id, candidate_username, content, created_at, updated_at)
    VALUES (1, 'candidate', 'sequence check', now(), now()) RETURNING id INTO new_id;
    IF new_id <> 50 THEN
        RAISE EXCEPTION 'A sequence already ahead was lowered';
    END IF;
    DELETE FROM gitinsight_auth.password_reset_tokens WHERE user_id = 4;
END
$$;
RESET ROLE;
SET LOCAL ROLE gitinsight_github_app;
SELECT count(*) FROM gitinsight_github.score_history;
ROLLBACK;
