defmodule Forge.Repo.Migrations.StripChangesetDiffs do
  use Ecto.Migration

  # A job's stored spec keeps the `changeset` input's name, commit and **the base it was made from**,
  # and no diff: the platform takes the diff from those two when the job is handed to a worker
  # (`docs/design/job-prompt.md` § The ticket's base). The diffs already stored were 110 MB of a
  # 119 MB table.
  #
  # **The base a job was made from** is not `tickets.base_commit`, which an update step has moved
  # since for some of them: it is the `to` of the ticket's last `ticket.base_moved` recorded before
  # the job's own `job.created`, else the `from` of the first one after, else the ticket's base now
  # (no move was ever recorded, so it never changed). Plain SQL and no application module, as
  # `EventRetention` is: a migration must keep meaning what it meant when it was written.
  #
  # `jobs` has no append-only trigger. `down` cannot put a diff back and does nothing.
  def up do
    execute("""
    UPDATE jobs j
    SET spec = jsonb_set(
      j.spec,
      '{inputs}',
      (
        SELECT jsonb_agg(
                 CASE
                   WHEN i.input ->> 'name' = 'changeset'
                     THEN (i.input - 'content') || jsonb_build_object('base', b.base)
                   ELSE i.input
                 END
                 ORDER BY i.ord
               )
        FROM jsonb_array_elements(j.spec -> 'inputs') WITH ORDINALITY AS i(input, ord)
      )
    )
    FROM (
      SELECT j2.id AS job_id,
             COALESCE(
               (
                 SELECT e.payload ->> 'to'
                 FROM events e
                 WHERE e.ticket_id = j2.ticket_id AND e.type = 'ticket.base_moved'
                   AND e.seq < c.seq
                 ORDER BY e.seq DESC
                 LIMIT 1
               ),
               (
                 SELECT e.payload ->> 'from'
                 FROM events e
                 WHERE e.ticket_id = j2.ticket_id AND e.type = 'ticket.base_moved'
                   AND e.seq > c.seq
                 ORDER BY e.seq ASC
                 LIMIT 1
               ),
               t.base_commit
             ) AS base
      FROM jobs j2
      LEFT JOIN tickets t ON t.id = j2.ticket_id
      LEFT JOIN LATERAL (
        SELECT e.seq FROM events e
        WHERE e.job_id = j2.id AND e.type = 'job.created'
        ORDER BY e.seq ASC LIMIT 1
      ) c ON TRUE
      WHERE jsonb_typeof(j2.spec -> 'inputs') = 'array'
        AND j2.spec -> 'inputs' @> '[{"name": "changeset"}]'
    ) b
    WHERE b.job_id = j.id
    """)
  end

  def down, do: :ok
end
