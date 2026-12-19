import spec from '../../../../docs/openapi.yaml?raw';

export const GET = () =>
  new Response(spec, { headers: { 'content-type': 'application/yaml' } });
