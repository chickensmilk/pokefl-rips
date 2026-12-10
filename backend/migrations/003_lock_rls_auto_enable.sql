-- Supabase's own helper for switching row security on; nothing in the browser needs to call it.
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
