INSERT INTO kernel_calls(kernel,call) VALUES(?,?) ON CONFLICT DO NOTHING RETURNING call AS call!
