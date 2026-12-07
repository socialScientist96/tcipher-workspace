// Tcipher workspace relay (2026-11fk)
// Passes the app's requests to the Supabase project unchanged: sign-in, data, live updates (WebSocket),
// files and functions. Only the Supabase API paths are relayed; anything else gets a short "ok" page.
// No keys live here: the app sends its own publishable key and the person's sign-in token, exactly as it
// would to supabase.co, and the database's own rules still decide what each person can see.
const TARGET = "pfdnziybqaumnofjknsj.supabase.co";
const PATHS = /^\/(auth|rest|realtime|storage|functions|graphql)\/v1(\/|$)/;

export default {
  async fetch(request) {
    const url = new URL(request.url);
    if (!PATHS.test(url.pathname)) {
      return new Response("Tcipher workspace relay is running.", { headers: { "content-type": "text/plain; charset=utf-8", "access-control-allow-origin": "*" } });
    }
    url.protocol = "https:";
    url.hostname = TARGET;
    url.port = "";
    // the same method, headers and body; a WebSocket upgrade passes straight through
    return fetch(new Request(url.toString(), request));
  },
};
