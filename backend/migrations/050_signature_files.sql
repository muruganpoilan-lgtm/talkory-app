-- Drawn host signatures are saved in host_files with kind 'signature', but the table's check never allowed it,
-- so every signature was rejected by the database. Safe to run repeatedly.
ALTER TABLE host_files DROP CONSTRAINT IF EXISTS host_files_kind_check;
ALTER TABLE host_files ADD CONSTRAINT host_files_kind_check
  CHECK (kind IN ('kyc_id', 'kyc_selfie', 'photo', 'photo_pending', 'agreement', 'signature'));
