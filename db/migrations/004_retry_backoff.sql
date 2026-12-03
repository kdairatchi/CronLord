-- Gap A: per-job retry backoff strategy.
--
-- jobs.retry_backoff — "linear" | "exponential". Default 'linear' here so a
--                      row that already exists (pre-migration) keeps the old
--                      behavior and nothing changes under operators. New rows
--                      written by the API/UI default to "exponential" at
--                      construction time (see Job#initialize), which is the
--                      safer modern default against thundering-herd on a
--                      flapping endpoint.

ALTER TABLE jobs ADD COLUMN retry_backoff TEXT NOT NULL DEFAULT 'linear';
