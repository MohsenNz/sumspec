import { readFile } from "node:fs/promises";
import { createServer } from "node:http";

const assets = new Map([
  ["/", {
    contentType: "text/html; charset=utf-8",
    body: await readFile(new URL("./index.html", import.meta.url)),
  }],
  ["/todos.js", {
    contentType: "text/javascript; charset=utf-8",
    body: await readFile(new URL("./todos.js", import.meta.url)),
  }],
]);

createServer((request, response) => {
  const asset = assets.get(request.url);
  if (!asset) {
    response.writeHead(404).end();
    return;
  }
  response.writeHead(200, { "Content-Type": asset.contentType }).end(asset.body);
}).listen(4173, "127.0.0.1");
