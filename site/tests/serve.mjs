import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { extname } from 'node:path';

const types = {
  '.html': 'text/html; charset=utf-8', '.css': 'text/css', '.js': 'text/javascript',
  '.webp': 'image/webp', '.png': 'image/png', '.jpg': 'image/jpeg', '.xml': 'application/xml',
};
const root = new URL('../dist/', import.meta.url);
createServer(async (request, response) => {
  const path = new URL(request.url, 'http://127.0.0.1').pathname;
  const file = path.match(/^\/beckon\/((?:assets\/)?[\w.-]+)?$/)?.[1] || (path === '/beckon/' && 'index.html');
  const type = file && types[extname(file)];
  const data = type && await readFile(new URL(file, root)).catch(() => null);
  if (!data) {
    response.writeHead(404).end();
    return;
  }
  response.writeHead(200, { 'Content-Type': type, 'X-Content-Type-Options': 'nosniff' }).end(data);
}).listen(4173, '127.0.0.1', () => console.log('http://127.0.0.1:4173/beckon/'));
