-- Bilan trading, mise à jour 3 : rappels quotidiens des plans de trading (notifications).
-- À coller dans Supabase, menu SQL Editor, puis Run. Le script peut être relancé sans risque.
-- Il faut aussi installer la fonction d'envoi « rappels » (voir le fichier rappels.ts).

-- 1. Les appareils qui veulent un rappel
create table if not exists public.push_abos (
  endpoint text primary key check (length(endpoint) between 10 and 1000),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  p256dh text not null check (length(p256dh) between 10 and 200),
  auth text not null check (length(auth) between 5 and 100),
  heure int not null default 18 check (heure between 0 and 23),
  tz text not null default 'Europe/Zurich' check (length(tz) between 1 and 60),
  cree timestamptz not null default now(),
  dernier date
);
create index if not exists push_abos_owner_idx on public.push_abos (owner);
alter table public.push_abos enable row level security;

create or replace function public.push_abos_tz() returns trigger language plpgsql set search_path = '' as $$
begin
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = new.tz) then new.tz := 'Europe/Zurich'; end if;
  return new;
end $$;
drop trigger if exists push_abos_tz on public.push_abos;
create trigger push_abos_tz before insert or update on public.push_abos for each row execute function public.push_abos_tz();

grant select, insert, update, delete on public.push_abos to authenticated;
drop policy if exists "abos lire" on public.push_abos;
create policy "abos lire" on public.push_abos for select to authenticated using (owner = (select auth.uid()));
drop policy if exists "abos ajouter" on public.push_abos;
create policy "abos ajouter" on public.push_abos for insert to authenticated with check (owner = (select auth.uid()) and not (select public.est_banni()));
drop policy if exists "abos modifier" on public.push_abos;
create policy "abos modifier" on public.push_abos for update to authenticated using (owner = (select auth.uid())) with check (owner = (select auth.uid()));
drop policy if exists "abos supprimer" on public.push_abos;
create policy "abos supprimer" on public.push_abos for delete to authenticated using (owner = (select auth.uid()));

-- 2. Réglages du robot d'envoi (lisibles seulement par le serveur)
create table if not exists public.push_config (
  id int primary key default 1 check (id = 1),
  cron text not null default replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''),
  vapid_public text,
  vapid_private text,
  dernier_passage timestamptz,
  derniers_envois int
);
alter table public.push_config enable row level security;
revoke all on public.push_config from anon, authenticated;
insert into public.push_config (id) values (1) on conflict (id) do nothing;

-- Clé publique des notifications (pour s'abonner)
create or replace function public.cle_push() returns text language sql stable security definer set search_path = '' as $$
  select vapid_public from public.push_config where id = 1
$$;

-- État des rappels (administratrice)
create or replace function public.etat_rappels() returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.est_admin() then raise exception 'Réservé à l''administrateur'; end if;
  return (select jsonb_build_object('pret', c.vapid_public is not null, 'dernier_passage', c.dernier_passage, 'derniers_envois', c.derniers_envois,
            'appareils', (select count(*) from public.push_abos), 'membres', (select count(distinct owner) from public.push_abos))
          from public.push_config c where c.id = 1);
end $$;

-- 3. Qui doit recevoir un rappel maintenant ? (appelée par la fonction d'envoi, chaque heure)
create or replace function public.rappels_a_envoyer()
returns table (endpoint text, p256dh text, auth text, titre text, texte text)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare a record; loc timestamp; jour date; jtxt text; n int; nom text; info jsonb;
begin
  for a in select * from public.push_abos loop
    loc := now() at time zone a.tz;
    jour := loc::date;
    jtxt := to_char(jour, 'YYYY-MM-DD');
    if extract(hour from loc)::int <> a.heure or (a.dernier is not null and a.dernier >= jour) then continue; end if;
    select count(*), min(d.data->>'nom'), (array_agg(d.data->'prochain' order by d.path))[1]
      into n, nom, info
      from public.docs d
     where d.owner = a.owner
       and d.parent = 'data/users/' || a.owner::text || '/journal/plans'
       and coalesce(d.data->>'actif', 'true') = 'true'
       and coalesce(d.data->>'fini', 'false') <> 'true'
       and coalesce(d.data->>'debut', '0000-00-00') <= jtxt
       and not (coalesce(d.data->'hist', '{}'::jsonb) ? jtxt)
       and not (coalesce(d.data->>'semaine', 'true') = 'true' and extract(isodow from jour) in (6, 7));
    if coalesce(n, 0) = 0 then continue; end if;
    update public.push_abos p set dernier = jour where p.endpoint = a.endpoint;
    endpoint := a.endpoint; p256dh := a.p256dh; auth := a.auth;
    titre := 'Votre plan du jour';
    if n = 1 and info is not null and jsonb_typeof(info) = 'object' then
      texte := coalesce(nom, 'Plan') || ' · jour ' || coalesce(info->>'jour', '?') || ' : objectif ' || coalesce(info->>'objectif', '') ||
               ', perte max ' || coalesce(info->>'perte', '') || '. Pensez à valider en vert ou en rouge.';
    else
      texte := n || ' plans attendent votre validation aujourd''hui.';
    end if;
    return next;
  end loop;
end $$;

revoke execute on function public.cle_push(), public.etat_rappels(), public.rappels_a_envoyer() from public, anon, authenticated;
grant execute on function public.cle_push(), public.etat_rappels() to authenticated;
grant execute on function public.rappels_a_envoyer() to service_role;
grant all on public.push_abos, public.push_config to service_role;

-- 4. Le réveil : chaque heure, la base appelle la fonction d'envoi
create extension if not exists pg_net;
create extension if not exists pg_cron with schema pg_catalog;
select cron.schedule('bilan-rappels', '0 * * * *', $job$
  select net.http_post(
    url := 'https://adbaxplykdvghxfgtsiu.supabase.co/functions/v1/rappels',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron', (select cron from public.push_config where id = 1)),
    body := '{}'::jsonb
  );
$job$);
