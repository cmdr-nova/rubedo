// Prints a Caddyfile that serves web/dist as the static site, with the
// response headers site-policy.mjs wrote to dist/_headers. The container image
// (web/Containerfile) runs it after the build, so the server always sends the
// policy that matches the built page.
import { readFile } from 'node:fs/promises';

const text = await readFile(
  new URL('../dist/_headers', import.meta.url),
  'utf8',
);
// _headers is a path pattern on its own line, then indented `Name: value` lines.
const rules = [];
for (const line of text.split('\n')) {
  if (!line.trim()) continue;
  if (!line.startsWith(' ')) {
    rules.push({ path: line.trim(), headers: [] });
    continue;
  }
  const [, name, value] = /^\s+([^:]+): (.*)$/.exec(line) ?? [];
  if (!name || !rules.length || /["`{}\n]/.test(value)) {
    throw new Error(`Cannot write this header for Caddy: ${line}`);
  }
  rules.at(-1).headers.push([name, value]);
}
if (!rules.some((rule) => rule.path === '/*' && rule.headers.length)) {
  throw new Error('dist/_headers has no site-wide headers');
}

const block = (rule, index) => {
  const lines = rule.headers.map(([name, value]) => `${name} "${value}"`);
  if (rule.path === '/*') {
    return `\theader {\n${lines.map((line) => `\t\t${line}`).join('\n')}\n\t}`;
  }
  return [
    `\t@rule${index} path ${rule.path}`,
    ...lines.map((line) => `\theader @rule${index} ${line}`),
  ].join('\n');
};

console.log(`{
	admin off
	auto_https off
}

# TLS ends in front of this server, at an ingress or load balancer.
:8080 {
	root * /srv
	# Build output that is configuration, not part of the site.
	@internal path /_headers
	respond @internal 404
${rules.map(block).join('\n')}
	file_server
}`);
