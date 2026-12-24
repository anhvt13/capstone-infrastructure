// Run from this directory with: node --test
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { test } from 'node:test';

let importCount = 0;

// Starts a local server, runs the handler once against it, and returns the parsed log line.
async function runAgainst(t, respond, env = {}) {
  let requests = 0;
  const server = createServer((req, res) => {
    requests += 1;
    respond(res);
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });

  const url = `http://127.0.0.1:${server.address().port}/driver/health`;
  return { ...(await runHandler(t, url, env)), requests };
}

async function runHandler(t, url, env = {}) {
  Object.assign(process.env, {
    DEEP_URL: url,
    EXPECTED_STRING: '"status":"UP"',
    REQUEST_TIMEOUT_MS: '300',
    METRIC_NAMESPACE: 'Capstone/DR',
    FORCE_FAIL: 'false',
    ...env,
  });
  // The function reads its settings when it loads, so every run needs a fresh copy.
  importCount += 1;
  const { handler } = await import(`./index.mjs?run=${importCount}`);

  const log = t.mock.method(console, 'log', () => {});
  await handler();
  const lines = log.mock.calls.map((call) => call.arguments[0]);
  log.mock.restore();

  assert.equal(lines.length, 1, 'writes exactly one log line');
  const line = JSON.parse(lines[0]);
  assertValidEmf(line);
  return { line };
}

function assertValidEmf(line) {
  assert.ok(Math.abs(Date.now() - line._aws.Timestamp) < 60_000);
  const [metrics] = line._aws.CloudWatchMetrics;
  assert.equal(metrics.Namespace, 'Capstone/DR');
  assert.deepEqual(metrics.Dimensions, [['Target']]);
  assert.equal(line.Target, 'primary-ap-southeast-1');
  assert.deepEqual(metrics.Metrics, [
    { Name: 'PrimaryDeepHealthy', Unit: 'Count' },
    { Name: 'PrimaryDeepLatency', Unit: 'Milliseconds' },
  ]);
  for (const { Name } of metrics.Metrics) assert.equal(typeof line[Name], 'number');
}

const reply = (status, body) => (res) => {
  res.writeHead(status, { 'Content-Type': 'application/json' });
  res.end(body);
};

test('200 and UP is healthy', async (t) => {
  const { line, requests } = await runAgainst(t, reply(200, '{"status":"UP"}'));
  assert.equal(line.PrimaryDeepHealthy, 1);
  assert.equal(line.deepDetail, 'HTTP 200');
  assert.equal(line.drill, false);
  assert.equal(requests, 1);
});

test('200 and DOWN is unhealthy', async (t) => {
  const { line } = await runAgainst(t, reply(200, '{"status":"DOWN"}'));
  assert.equal(line.PrimaryDeepHealthy, 0);
});

for (const status of [500, 503]) {
  test(`${status} is unhealthy, whatever the body says`, async (t) => {
    const { line } = await runAgainst(t, reply(status, '{"status":"UP"}'));
    assert.equal(line.PrimaryDeepHealthy, 0);
    assert.equal(line.deepDetail, `HTTP ${status}`);
  });
}

test('no answer before the timeout is unhealthy', async (t) => {
  const { line } = await runAgainst(t, () => {});
  assert.equal(line.PrimaryDeepHealthy, 0);
  assert.match(line.deepDetail, /^TimeoutError/);
});

test('connection refused is unhealthy', async (t) => {
  // Take a free port, then close it, so nothing is listening there.
  const server = createServer();
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));

  const { line } = await runHandler(t, `http://127.0.0.1:${port}/driver/health`);
  assert.equal(line.PrimaryDeepHealthy, 0);
});

test('a drill reports unhealthy without sending a request', async (t) => {
  const { line, requests } = await runAgainst(t, reply(200, '{"status":"UP"}'), { FORCE_FAIL: 'true' });
  assert.equal(line.PrimaryDeepHealthy, 0);
  assert.equal(line.drill, true);
  assert.equal(requests, 0);
});
