import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { checkRuntime, node20Prefix, runtimePins } from './compatibility.mjs';

// Isolate the node binary so npm scripts keep using the developer's Node.
const { node20 } = await runtimePins();
if (process.platform === 'linux' && process.env[node20.environment] === undefined && !existsSync(node20.executable)) {
  execFileSync('npm', ['install', '--prefix', node20Prefix, '--ignore-scripts', '--no-save',
    '--no-audit', '--no-fund', `node-linux-${process.arch}@${node20.version.slice(1)}`], { stdio: 'inherit' });
  checkRuntime(node20);
}
