# albedo_ext_searxng

Enable `searxng` globally in `/extensions`. Set your instance's base URL in
`extensions.json`, for example:

```json
{ "searxng": { "endpoint": "http://localhost:8080" } }
```

There is no default instance. The daemon must be able to reach the URL, and the
instance must enable `json` in its
[`search.formats`](https://docs.searxng.org/dev/search_api.html).

Put SearXNG first in `/web-search` to prefer it. Turn off the other providers if
a failed or empty search should not send the query elsewhere. SearXNG returns
sources without a written answer.
