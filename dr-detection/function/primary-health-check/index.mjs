const NAMESPACE = process.env.METRIC_NAMESPACE ?? 'Capstone/DR';
const TIMEOUT_MS = Number(process.env.REQUEST_TIMEOUT_MS ?? 5000);
const EXPECTED = process.env.EXPECTED_STRING;            // "status":"UP"
const FORCE_FAIL = process.env.FORCE_FAIL === 'true';    // DR drill switch

async function check(url) {
  const started = Date.now();
  if (FORCE_FAIL) return { healthy: 0, latencyMs: 0, detail: 'drill: forced failure' };
  try {
    const res = await fetch(url, {
      signal: AbortSignal.timeout(TIMEOUT_MS),
      headers: { 'User-Agent': 'capstone-dr-health-check' },
    });
    const body = await res.text();
    const healthy = res.status === 200 && body.includes(EXPECTED) ? 1 : 0;
    return { healthy, latencyMs: Date.now() - started, detail: `HTTP ${res.status}` };
  } catch (err) {
    // Timeout, DNS or TCP failure means the target is unhealthy, NOT that this function failed.
    return { healthy: 0, latencyMs: Date.now() - started, detail: `${err.name}: ${err.message}` };
  }
}

export const handler = async () => {
  const deep = await check(process.env.DEEP_URL);

  // CloudWatch Embedded Metric Format: metrics are extracted from this log line.
  // No cloudwatch:PutMetricData call, no SDK, no extra IAM.
  console.log(JSON.stringify({
    _aws: {
      Timestamp: Date.now(),
      CloudWatchMetrics: [{
        Namespace: NAMESPACE,
        Dimensions: [['Target']],
        Metrics: [
          { Name: 'PrimaryDeepHealthy', Unit: 'Count' },
          { Name: 'PrimaryDeepLatency', Unit: 'Milliseconds' },
        ],
      }],
    },
    Target: 'primary-ap-southeast-1',
    PrimaryDeepHealthy: deep.healthy,
    PrimaryDeepLatency: deep.latencyMs,
    deepDetail: deep.detail,    // logged for triage, not a metric
    drill: FORCE_FAIL,
  }));
};
