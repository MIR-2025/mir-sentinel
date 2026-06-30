// mir-log-parser — public entry point.
// A tolerant, zero-dependency parser for heterogeneous web/access log lines.
export { parseLine, _internals } from './src/logParser.js';
export { isProxyIp } from './src/netblocks.js';
