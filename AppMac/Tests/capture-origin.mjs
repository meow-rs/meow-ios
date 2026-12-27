// Local fixtures for HTTPCaptureTests. The working directory is private and
// removed by the test. No certificates are installed in the system keychain.
import { execFileSync } from 'node:child_process'
import { once } from 'node:events'
import { readFileSync, writeFileSync } from 'node:fs'
import { createServer as http } from 'node:http'
import { createServer as https } from 'node:https'
import { createServer as tcp } from 'node:net'

process.umask(0o077)
const openssl = (...args) => execFileSync('/usr/bin/openssl', args, { timeout: 5000, stdio: 'pipe' })
writeFileSync('ca.cnf', `[req]
distinguished_name = dn
x509_extensions = extensions
[dn]
[extensions]
basicConstraints = critical,CA:TRUE
`)
for (const name of ['proxy', 'origin']) {
    openssl('req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
        '-config', 'ca.cnf', '-subj', '/CN=' + name, '-keyout', name + '.key', '-out', name + '.pem')
}
openssl('pkcs12', '-export', '-inkey', 'proxy.key', '-in', 'proxy.pem',
    '-out', 'proxy.p12', '-passout', 'pass:fixture')
writeFileSync('pass', 'fixture\n')
openssl('req', '-new', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=fixture.test',
    '-keyout', 'server.key', '-out', 'server.csr')
writeFileSync('extensions', 'subjectAltName=DNS:fixture.test\n')
openssl('x509', '-req', '-in', 'server.csr', '-CA', 'origin.pem', '-CAkey', 'origin.key',
    '-set_serial', '42', '-days', '1', '-extfile', 'extensions', '-out', 'server.pem')

async function listen(server) {
    server.listen(0, '127.0.0.1')
    await once(server, 'listening')
    return server.address().port
}

async function respond(request, response) {
    let body = ''
    for await (const chunk of request) body += chunk
    response.setHeader('Set-Cookie', 'example=private-value')
    response.end('origin-' + body)
}

const plain = await listen(http(respond))
const secure = await listen(https({
    key: readFileSync('server.key'),
    cert: readFileSync('server.pem'),
}, respond))
const proxy = tcp()
const dns = tcp()
const mixed = await listen(proxy)
const dnsPort = await listen(dns)
proxy.close()
dns.close()
writeFileSync('request.js', '$done({body: $request.body.toUpperCase()})')
writeFileSync('reply.js', '$done({body: $response.body + "-first"})')
process.stdin.on('end', () => process.exit(0))
process.stdin.resume()
console.log(JSON.stringify({ plain, secure, mixed, dnsPort }))
