-- Hidden maintenance / break-glass super admins (developer accounts).
-- A profile flagged is_system is a normal super_admin: it signs in and sees the whole platform
-- like any super admin, and its actions stay recorded in the audit log and order history under
-- its name ("Support technique"). It is only hidden from the app's user management (Settings >
-- Users and the secretaries' WhatsApp contacts) and cannot be edited or disabled from the app.
-- It is created and managed directly in Supabase (auth.users + a profiles row), never from the UI.

alter table public.profiles
  add column if not exists is_system boolean not null default false;

-- Settings > Users: never list system accounts.
create or replace function public.admin_list_users()
returns table (
  id uuid, full_name text, email text, role public.app_role, store_id uuid,
  is_active boolean, locale public.app_locale, created_at timestamptz,
  invited_at timestamptz, email_confirmed_at timestamptz, last_sign_in_at timestamptz,
  whatsapp_e164 text
)
language plpgsql stable security definer set search_path = ''
as $$
#variable_conflict use_column
begin
  if not public.is_super_admin() then
    raise exception 'OPTICOR:FORBIDDEN';
  end if;
  return query
    select p.id, p.full_name, p.email, p.role, p.store_id, p.is_active, p.locale, p.created_at,
           u.invited_at, u.email_confirmed_at, u.last_sign_in_at, p.whatsapp_e164
      from public.profiles p
      join auth.users u on u.id = p.id
     where not p.is_system
     order by p.is_active desc, p.full_name;
end;
$$;

-- Secretaries' WhatsApp contacts: never a system account.
create or replace function public.admin_contacts()
returns table (id uuid, full_name text, whatsapp_e164 text)
language plpgsql stable security definer set search_path = ''
as $$
#variable_conflict use_column
begin
  perform private.require_role();
  return query
    select p.id, p.full_name, p.whatsapp_e164
      from public.profiles p
     where p.role = 'super_admin' and p.is_active and p.whatsapp_e164 is not null
       and not p.is_system
       and p.id <> (select auth.uid())
     order by p.full_name;
end;
$$;

-- A system account cannot be changed or disabled from the app, and it never counts as the
-- business's last super admin (there must always remain a visible, non-system super admin).
create or replace function public.admin_update_user_access(
  p_user_id uuid, p_role public.app_role, p_store_id uuid, p_is_active boolean
)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_old public.profiles;
begin
  if not public.is_super_admin() then
    raise exception 'OPTICOR:FORBIDDEN';
  end if;
  if p_user_id = auth.uid() then
    raise exception 'OPTICOR:SELF_CHANGE';
  end if;

  select * into v_old from public.profiles where id = p_user_id for update;
  if not found then
    raise exception 'OPTICOR:NOT_FOUND';
  end if;
  if v_old.is_system then
    raise exception 'OPTICOR:FORBIDDEN';
  end if;

  if v_old.role = 'super_admin' and v_old.is_active
     and (p_role <> 'super_admin' or not p_is_active)
     and not exists (
       select 1 from public.profiles
        where role = 'super_admin' and is_active and not is_system and id <> p_user_id
     ) then
    raise exception 'OPTICOR:LAST_SUPER_ADMIN';
  end if;

  update public.profiles
     set role = p_role,
         store_id = case when p_role = 'super_admin' then null else p_store_id end,
         is_active = p_is_active
   where id = p_user_id;

  if v_old.role is distinct from p_role
     or v_old.store_id is distinct from (case when p_role = 'super_admin' then null else p_store_id end)
     or v_old.is_active is distinct from p_is_active then
    delete from auth.sessions where user_id = p_user_id;
  end if;
end;
$$;
