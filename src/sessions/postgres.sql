CREATE TABLE IF NOT EXISTS public.uwz_sessions (
    session_id uuid PRIMARY KEY,
    expires_at_s bigint NOT NULL
);
CREATE INDEX IF NOT EXISTS uwz_sessions_expiry ON public.uwz_sessions (expires_at_s);
