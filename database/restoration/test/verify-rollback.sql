DO $$
BEGIN
    IF (SELECT count(*) FROM gitinsight_auth.users) <> 3
       OR (SELECT password FROM gitinsight_auth.users WHERE id = 1) <> 'fixture-old-one'
       OR to_regclass('gitinsight_admin.restoration_history') IS NOT NULL
       OR NOT has_table_privilege('anon', 'public.users', 'SELECT')
       OR (SELECT last_value FROM gitinsight_auth.recruiter_notes_id_seq) <> 50
    THEN
        RAISE EXCEPTION 'Rehearsal left persisted changes';
    END IF;
END
$$;
