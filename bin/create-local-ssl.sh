#!/bin/bash

# =============================================================================
# Local HTTPS Setup (Bash Wrapper around Node.js)
# =============================================================================

set -e

# 1. Prerequisite Checks
command -v node >/dev/null 2>&1 || { echo >&2 "Error: Node.js is not installed."; exit 1; }
command -v npm >/dev/null 2>&1 || { echo >&2 "Error: NPM is not installed."; exit 1; }
command -v mkcert >/dev/null 2>&1 || { echo >&2 "Error: mkcert is not installed globally."; exit 1; }

# 2. Setup Temporary Execution Environment
# We use a temp dir to avoid polluting your current folder with node_modules
WORK_DIR=$(mktemp -d)
SCRIPT_PATH="$WORK_DIR/setup.js"
LOCAL_SCRIPT_DIR=$(dirname "$(realpath "$0")")

# Cleanup function (runs on exit)
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "--> Initializing setup environment..."
cd "$WORK_DIR"

# Create a package.json to manage the yaml dependency
echo '{"name": "setup-script", "private": true, "dependencies": {"js-yaml": "^4.1.0"}}' > package.json

# Install dependencies silently
npm install --silent --no-audit --no-fund

# 3. Create the Node.js Script
# We inject the JS code into the temp file here
cat << 'EOF' > setup.js
const fs = require('fs');
const path = require('path');
const yaml = require('js-yaml');
const { execSync } = require('child_process');

// Configuration
const CONFIG = {
    // Relative to where the bash script was called (process.cwd), not this temp file
    overridePath: path.resolve(process.argv[2], '../docker-compose.override.yml'),
    certsDir: path.resolve(process.argv[2], '../docker/certs'),
    defaultHost: 'keycloak.hawk.local',
    loopbackIp: '127.89.8.8',
    containerCertPath: '/container/custom/certs',
    certName: 'cert.pem',
    keyName: 'key.pem'
};

const LOG = {
    info: (msg) => console.log(`\x1b[34m[INFO]\x1b[0m ${msg}`),
    success: (msg) => console.log(`\x1b[32m[OK]\x1b[0m ${msg}`),
    warn: (msg) => console.log(`\x1b[33m[WARN]\x1b[0m ${msg}`),
    error: (msg) => { console.error(`\x1b[31m[ERR]\x1b[0m ${msg}`); process.exit(1); }
};

// --- Helper: Get or Create Service ---
function getService(doc, serviceName) {
    if (!doc.services) doc.services = {};
    if (!doc.services[serviceName]) doc.services[serviceName] = {};
    return doc.services[serviceName];
}

// --- Helper: Update Environment Variable (Handles Array format) ---
function setEnvVar(service, key, value) {
    if (!service.environment) service.environment = [];

    // Normalize to array if it's currently an object (docker-compose supports both)
    if (!Array.isArray(service.environment)) {
        const envArr = [];
        for (const [k, v] of Object.entries(service.environment)) {
            envArr.push(`${k}=${v}`);
        }
        service.environment = envArr;
    }

    const index = service.environment.findIndex(e => e.startsWith(`${key}=`));
    const entry = `${key}=${value}`;

    if (index !== -1) {
        service.environment[index] = entry;
    } else {
        service.environment.push(entry);
    }
    return value; // Return the value used
}

// --- Helper: Get Environment Variable ---
function getEnvVar(service, key) {
    if (!service.environment || !Array.isArray(service.environment)) return null;
    const entry = service.environment.find(e => e.startsWith(`${key}=`));
    return entry ? entry.split('=')[1] : null;
}

// --- Helper: Ensure List Item Exists ---
function ensureListItem(list, item) {
    if (!list.includes(item)) list.push(item);
}

// === MAIN LOGIC ===

try {
    // 1. Load or Create YAML
    let doc = { version: '3.7', services: {} };
    if (fs.existsSync(CONFIG.overridePath)) {
        LOG.info(`Loading existing file: ${CONFIG.overridePath}`);
        doc = yaml.load(fs.readFileSync(CONFIG.overridePath, 'utf8')) || doc;
    } else {
        LOG.info(`Creating new file: ${CONFIG.overridePath}`);
    }

    // 2. Configure NGINX Service
    const nginx = getService(doc, 'nginx');

    // Determine Project Host
    let host = getEnvVar(nginx, 'DOCKER_PROJECT_HOST');
    if (!host) {
        host = CONFIG.defaultHost;
        setEnvVar(nginx, 'DOCKER_PROJECT_HOST', host);
        LOG.info(`Set DOCKER_PROJECT_HOST to default: ${host}`);
    } else {
        LOG.info(`Using existing DOCKER_PROJECT_HOST: ${host}`);
    }

    // Set other Nginx vars
    setEnvVar(nginx, 'DOCKER_PROJECT_IP', CONFIG.loopbackIp);
    setEnvVar(nginx, 'DOCKER_PROJECT_PROTOCOL', 'https');

    // Set Nginx Ports (Loopback Only)
    nginx.ports = nginx.ports || [];
    ensureListItem(nginx.ports, `${CONFIG.loopbackIp}:80:80`);
    ensureListItem(nginx.ports, `${CONFIG.loopbackIp}:443:443`);

    // Set Nginx Volumes
    nginx.volumes = nginx.volumes || [];
    ensureListItem(nginx.volumes, `./docker/certs:${CONFIG.containerCertPath}`);

    // 3. Configure KEYCLOAK Service
    const keycloak = getService(doc, 'keycloak');
    setEnvVar(keycloak, 'KC_HOSTNAME', `https://${host}`);
    LOG.success(`Configured Keycloak KC_HOSTNAME`);

    // 4. Save YAML
    fs.writeFileSync(CONFIG.overridePath, yaml.dump(doc, {
        lineWidth: -1, // Don't line-break long strings
        quotingType: '"'
    }));
    LOG.success("Updated docker-compose.override.yml");

    // 5. Generate Certificates (mkcert)
    if (!fs.existsSync(CONFIG.certsDir)) fs.mkdirSync(CONFIG.certsDir, { recursive: true });

    LOG.info("Generating Certificates via mkcert...");
    const keyPath = path.join(CONFIG.certsDir, CONFIG.keyName);
    const certPath = path.join(CONFIG.certsDir, CONFIG.certName);

    execSync(`mkcert -key-file "${keyPath}" -cert-file "${certPath}" "${host}" "${CONFIG.loopbackIp}" "localhost" "127.0.0.1"`, { stdio: 'inherit' });
    LOG.success("Certificates generated.");

    // 6. Update /etc/hosts via sudo
    LOG.info("Updating /etc/hosts (Sudo may prompt)...");

    const hostsEntry = `${CONFIG.loopbackIp} ${host}`;

    // Check if entry exists
    try {
        execSync(`grep -Fq "${hostsEntry}" /etc/hosts`);
        LOG.info("Hosts entry already exists. Sudo not required.");
    } catch (e) {
        // Grep failed (entry not found), apply update
        // FIX: Ensure we prepend a newline to avoid appending to a generic line
        const entryToWrite = `\n${hostsEntry}`;
        execSync(`echo "${entryToWrite}" | sudo tee -a /etc/hosts > /dev/null`, { stdio: 'inherit' });
        LOG.success("Hosts file updated.");
    }

    // 7. Final Output
    console.log('\n===========================================================');
    LOG.success("Setup Complete!");
    console.log(`URL:     https://${host}`);
    console.log('Action:  Restart your containers to apply changes.');
    console.log('         $ docker-compose down && docker-compose up -d');
    console.log('===========================================================');

} catch (err) {
    LOG.error(err.message);
}
EOF

# 4. Run the generated Node script
# We pass the ORIGINAL current working directory (OLDPWD or starts from where script is run)
# 'cd -' is not reliable here because we are in a subshell or specific context,
# so we pass the directory where the user ran the command from.
node setup.js "$LOCAL_SCRIPT_DIR"
