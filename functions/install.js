const PAGE = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Install Arc Alive</title>
<body style="font-family: system-ui, sans-serif">
To install, run <a href="#" onclick="navigator.clipboard.writeText(this.innerText);this.nextSibling.textContent=' (copied)';return false"><code>curl -fsSL https://arc.axu.dev/install | bash</code></a> (click to copy)
`;

export async function onRequestGet(context) {
  const accept = context.request.headers.get("Accept") || "";
  if (accept.includes("text/html")) {
    return new Response(PAGE, {
      headers: {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "public, max-age=300, must-revalidate",
        "Vary": "Accept",
      },
    });
  }
  const script = await context.next();
  const headers = new Headers(script.headers);
  headers.append("Vary", "Accept");
  return new Response(script.body, { status: script.status, statusText: script.statusText, headers });
}
