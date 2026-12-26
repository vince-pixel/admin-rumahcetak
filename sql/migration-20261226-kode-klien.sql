-- ============================================================
-- Migration 2026-12-26: kode per KLIEN (bukan per pesanan)
-- ------------------------------------------------------------
-- Tujuan: satu klien cukup memasukkan 1 kode di menu
-- "Pesanan Saya" untuk melihat progres SEMUA pesanannya.
--
-- Isi:
--   1. Tabel clients (id, code unik acak, name, wa, created_at)
--   2. Kolom orders.client_id -> clients(id)
--   3. Backfill pesanan lama: dikelompokkan per nomor WhatsApp
--      ternormalisasi (fallback nama klien, terakhir per pesanan),
--      tiap kelompok dibuatkan satu kode klien.
--   4. RPC publik track_client(p_code): daftar pesanan klien itu
--      (tanpa harga/modal/nomor WA), menghormati show_until.
--   5. RLS clients: hanya admin (is_admin(), wajib aal2).
--      Publik hanya bisa lewat RPC track_client.
-- RPC lama track_order TIDAK dihapus: kode pesanan lama yang
-- sudah terlanjur dibagikan tetap bisa dipakai, dan ulasan
-- tetap per pesanan selesai.
--
-- Aman dijalankan lebih dari sekali (idempoten): backfill hanya
-- menyentuh pesanan yang client_id-nya masih kosong.
--
-- ------------------------------------------------------------
-- SEBELUM MENJALANKAN (wajib, sesuai kesepakatan):
--   1. Unduh backup lengkap dari dashboard (Pengaturan > Backup
--      data) dan simpan di tempat aman.
--   2. Catat jumlah baris sebelum migration:
--        select count(*) from orders;
--   3. Minta persetujuan pemilik, lalu jalankan file ini utuh di
--      Supabase > SQL Editor > Run.
--   4. Verifikasi sesudahnya:
--        select count(*) from clients;
--        select count(*) from orders where client_id is null; -- harus 0
--        select code, name, wa from clients order by created_at desc limit 5;
--        -- uji RPC dengan salah satu kode klien di atas:
--        select track_client('RC-XXXXXXXXXX');
--        -- kode salah harus mengembalikan null:
--        select track_client('RC-SALAH1234');
--   5. Urutan rilis: migration ini DULU, lalu merge dashboard,
--      lalu merge web. Web baru tetap berfungsi sebelum migration
--      (fallback ke track_order), dashboard baru menampilkan
--      peringatan bila tabel clients belum ada.
--
-- ROLLBACK (bila perlu; kode klien yang sudah dibagikan hangus):
--   drop function if exists track_client(text);
--   alter table orders drop column if exists client_id;
--   drop table if exists clients;
--   -- lalu pulihkan data dari backup bila ada yang berubah.
-- ============================================================

-- 1. Tabel klien ------------------------------------------------
create table if not exists clients (
  id bigint generated always as identity primary key,
  code text unique not null,
  name text default '',
  wa text default '',
  created_at timestamptz default now(),
  updated_at timestamptz default now());

-- 2. Relasi pesanan -> klien ------------------------------------
alter table orders
  add column if not exists client_id bigint references clients(id) on delete set null;
create index if not exists orders_client_id_idx on orders(client_id);

-- 3. Pembuat kode klien acak: RC- + 10 karakter tanpa huruf ambigu
--    (31^10 ≈ 8,2e14 kombinasi, cukup untuk kode yang dibagikan manual)
create or replace function gen_client_code() returns text
language plpgsql volatile set search_path = public as $$
declare
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  raw bytea := decode(md5(random()::text || clock_timestamp()::text || txid_current()::text), 'hex');
  out_code text := 'RC-';
  i int;
begin
  for i in 0..9 loop
    out_code := out_code || substr(alphabet, 1 + (get_byte(raw, i) % length(alphabet)), 1);
  end loop;
  return out_code;
end $$;

-- 4. Backfill: kelompokkan pesanan lama per klien ----------------
do $$
declare
  grp record;
  new_id bigint;
  tries int;
begin
  for grp in
    select
      case
        when length(regexp_replace(coalesce(client_wa,''), '\D', '', 'g')) >= 9
          then 'wa:' || regexp_replace(
                 regexp_replace(regexp_replace(client_wa, '\D', '', 'g'), '^0', '62'),
                 '^8', '628')
        when trim(coalesce(client_name,'')) <> ''
          then 'name:' || lower(trim(client_name))
        else 'order:' || id::text
      end as gkey,
      (array_agg(id order by created_at desc))[1] as any_id,
      array_agg(id) as order_ids,
      (array_agg(nullif(trim(client_name),'') order by created_at desc)
         filter (where trim(coalesce(client_name,'')) <> ''))[1] as gname,
      (array_agg(regexp_replace(
                 regexp_replace(regexp_replace(client_wa, '\D', '', 'g'), '^0', '62'),
                 '^8', '628') order by created_at desc)
         filter (where length(regexp_replace(coalesce(client_wa,''), '\D', '', 'g')) >= 9))[1] as gwa
    from orders
    where client_id is null
    group by gkey
  loop
    -- pakai klien lama bila nomor WA-nya sudah terdaftar (migration diulang)
    new_id := null;
    if grp.gwa is not null then
      select id into new_id from clients where wa = grp.gwa limit 1;
    end if;
    if new_id is null then
      tries := 0;
      loop
        tries := tries + 1;
        begin
          insert into clients(code, name, wa)
          values (gen_client_code(), coalesce(grp.gname,''), coalesce(grp.gwa,''))
          returning id into new_id;
          exit;
        exception when unique_violation then
          if tries >= 10 then raise; end if;
        end;
      end loop;
    end if;
    update orders set client_id = new_id where id = any(grp.order_ids);
  end loop;
end $$;

-- 5. RLS: clients hanya admin -----------------------------------
alter table clients enable row level security;
drop policy if exists admin_all_clients on clients;
create policy admin_all_clients on clients
  for all using (is_admin()) with check (is_admin());

-- 6. RPC publik: satu kode klien -> semua progres pesanannya -----
--    Tanpa harga/modal/nomor WA/nama. Kode salah -> null (generik).
create or replace function track_client(p_code text) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'orders', coalesce((
      select json_agg(json_build_object(
               'code', o.code, 'type', o.type, 'product', o.product,
               'qty', o.qty, 'stage', o.stage, 'updated', o.updated_at,
               'note', o.note, 'courier', o.courier, 'resi', o.resi,
               'link', o.link, 'deadline', o.deadline)
             order by o.created_at desc)
      from orders o
      where o.client_id = c.id
        and (o.show_until is null or o.show_until >= current_date)
    ), '[]'::json))
  from clients c
  where c.code = upper(trim(p_code))
$$;

grant execute on function track_client(text) to anon, authenticated;
