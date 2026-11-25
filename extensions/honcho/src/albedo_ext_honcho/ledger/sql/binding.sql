SELECT b.*,
       EXISTS(SELECT 1 FROM honcho_forks f WHERE f.session=b.session AND f.state='requested') AS clone_requested
FROM honcho_bindings b WHERE b.session=@session
