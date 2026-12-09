-- Included by restore.sql. For an independently approved containment change,
-- run this file inside a transaction (psql -X -v ON_ERROR_STOP=1 -1 -f ...).
DO $security$
DECLARE
    table_name text;
    columns text;
    api_role text;
    id_sequence regclass;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'users', 'password_reset_tokens', 'recruiter_notes',
        'saved_candidates', 'job_match_jobs', 'score_history'
    ] LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', table_name);
        EXECUTE format(
            'REVOKE ALL PRIVILEGES ON public.%I FROM PUBLIC, anon, authenticated, service_role',
            table_name
        );
        SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum)
          INTO columns FROM pg_attribute
         WHERE attrelid = format('public.%I', table_name)::regclass
           AND attnum > 0 AND NOT attisdropped;
        EXECUTE format(
            'REVOKE ALL PRIVILEGES (%s) ON public.%I FROM PUBLIC, anon, authenticated, service_role',
            columns, table_name
        );
        id_sequence := pg_get_serial_sequence(format('public.%I', table_name), 'id')::regclass;
        IF id_sequence IS NOT NULL THEN
            EXECUTE format('REVOKE ALL ON SEQUENCE %s FROM PUBLIC, anon, authenticated, service_role', id_sequence);
        END IF;
        FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
            IF has_any_column_privilege(api_role, format('public.%I', table_name), 'SELECT, INSERT, UPDATE, REFERENCES')
                OR has_table_privilege(api_role, format('public.%I', table_name), 'DELETE, TRUNCATE, TRIGGER')
                OR (id_sequence IS NOT NULL AND has_sequence_privilege(api_role, id_sequence, 'SELECT, UPDATE, USAGE'))
            THEN
                RAISE EXCEPTION 'Effective API privileges remain on public.% for %', table_name, api_role;
            END IF;
        END LOOP;
    END LOOP;
END
$security$;
