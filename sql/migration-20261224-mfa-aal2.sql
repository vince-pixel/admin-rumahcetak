-- Migration 2026-12-24: wajibkan MFA (aal2) di level database.
--
-- Masalah: is_admin() sebelumnya hanya memeriksa keanggotaan tabel admins.
-- Sesi yang baru lolos kata sandi (aal1, belum memasukkan kode authenticator)
-- tetap bisa memanggil API Supabase langsung dan melewati layar MFA di panel.
--
-- Perbaikan: is_admin() kini juga mensyaratkan klaim aal = 'aal2' pada JWT.
-- Semua policy yang memakai is_admin() (tabel admin + storage media) otomatis
-- ikut terlindungi tanpa perlu mengubah policy satu per satu.
--
-- Aman dijalankan ulang (idempotent). Jalankan setelah backup, lalu uji:
--   1. anon            -> katalog publik terbaca, tabel admin kosong/tertutup
--   2. admin aal1      -> tabel admin tertutup (is_admin() = false)
--   3. admin aal2      -> panel berfungsi normal
--
-- Rollback bila perlu: kembalikan definisi lama di sql/schema.sql.

create or replace function is_admin() returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
     and exists (select 1 from admins where user_id = auth.uid()) $$;
