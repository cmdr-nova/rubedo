INSERT INTO honcho_outbox(session,seq,part,peer,source_key,content,copy_remote,copy_source,copy_receipt)
SELECT f.session, r.seq+m.delta, r.part,'', b.remote || '-' || (r.seq+m.delta) || '-' || r.part,'',f.parent_remote,r.source_key,r.receipt
FROM honcho_forks f
JOIN honcho_bindings b ON b.session=f.session
JOIN honcho_fork_runs m ON m.session=f.session
JOIN honcho_receipts r ON r.session=f.parent AND r.seq BETWEEN m.first_seq AND m.last_seq
WHERE f.session=@session AND f.state='requested'
