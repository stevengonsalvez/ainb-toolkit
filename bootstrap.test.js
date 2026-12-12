const fs = require('fs');
const path = require('path');
const os = require('os');
const { execSync, execFileSync } = require('child_process');

// De-dup: read the SINGLE source-of-truth TOOL_CONFIG straight from
// bootstrap.js (`--dump-config` prints it as JSON), instead of a hand-copied
// map that silently drifts from the installer. execSync keeps this jest-safe
// (no ESM dynamic-import flag needed).
const TOOL_CONFIG = JSON.parse(
    execSync('node bootstrap.js --dump-config', { cwd: __dirname }).toString()
);

const ALWAYS_COPY_RULES = [
    'rule-interpreter-rule.md',
    'rulestyle-rule.md',
];

describe('CLI Rule Copier', () => {
    const tempDir = path.join(__dirname, 'tmp-test-folder');
    const homeDir = os.homedir();

    afterEach(() => {
        if (fs.existsSync(tempDir)) {
            fs.rmSync(tempDir, { recursive: true, force: true });
        }
    });

    it('installs Spec Kit assets via git clone using --sdd (local fake repo)', () => {
        const fakeRepo = path.join(tempDir, 'fake-spec-kit');
        const mk = (p, content='') => { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, content); };
        mk(path.join(fakeRepo, '.claude/commands/specify.md'), 'specify');
        mk(path.join(fakeRepo, '.claude/commands/plan.md'), 'plan');
        mk(path.join(fakeRepo, '.claude/commands/tasks.md'), 'tasks');
        mk(path.join(fakeRepo, 'templates/plan-template.md'), 'plan-template');
        mk(path.join(fakeRepo, 'templates/spec-template.md'), 'spec-template');
        mk(path.join(fakeRepo, 'templates/tasks-template.md'), 'tasks-template');
        mk(path.join(fakeRepo, 'templates/agent-file-template.md'), 'agent-file');
        mk(path.join(fakeRepo, 'memory/constitution.md'), 'constitution');
        mk(path.join(fakeRepo, 'scripts/create-new-feature.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/setup-plan.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/check-task-prerequisites.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/common.sh'), '');
        mk(path.join(fakeRepo, 'scripts/get-feature-paths.sh'), '');
        mk(path.join(fakeRepo, 'scripts/update-agent-context.sh'), '');
        execSync('git init && git add . && git -c user.name="T" -c user.email="t@e" commit -m init', { cwd: fakeRepo, stdio: 'pipe' });

        const target = path.join(tempDir, 'sdd-project');
        fs.mkdirSync(target, { recursive: true });

        execSync(`node bootstrap.js --sdd --targetFolder=${target}`, { stdio: 'pipe', env: { ...process.env, SPEC_KIT_REPO: fakeRepo } });

        // Commands copied (the SDD installer namespaces them with an `sdd-` prefix)
        expect(fs.existsSync(path.join(target, '.claude', 'commands', 'sdd-specify.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, '.claude', 'commands', 'sdd-plan.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, '.claude', 'commands', 'sdd-tasks.md'))).toBe(true);

        // Scripts copied and executable
        const scripts = [
            'create-new-feature.sh',
            'setup-plan.sh',
            'check-task-prerequisites.sh',
            'common.sh',
            'get-feature-paths.sh',
            'update-agent-context.sh',
        ];
        for (const s of scripts) {
            const p = path.join(target, 'scripts', s);
            expect(fs.existsSync(p)).toBe(true);
            const mode = fs.statSync(p).mode & 0o111;
            expect(mode).toBeGreaterThan(0);
        }

        // Templates
        expect(fs.existsSync(path.join(target, 'templates', 'spec-template.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'templates', 'plan-template.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'templates', 'tasks-template.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'templates', 'agent-file-template.md'))).toBe(true);

        // Memory
        expect(fs.existsSync(path.join(target, 'memory', 'constitution.md'))).toBe(true);
    });

    it('creates .bak when overwriting different SDD template', () => {
        const fakeRepo = path.join(tempDir, 'fake-spec-kit-bak');
        const mk = (p, content='') => { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, content); };
        mk(path.join(fakeRepo, '.claude/commands/specify.md'), 'specify');
        mk(path.join(fakeRepo, '.claude/commands/plan.md'), 'plan');
        mk(path.join(fakeRepo, '.claude/commands/tasks.md'), 'tasks');
        mk(path.join(fakeRepo, 'templates/plan-template.md'), 'plan-template');
        mk(path.join(fakeRepo, 'templates/spec-template.md'), 'spec-template');
        mk(path.join(fakeRepo, 'templates/tasks-template.md'), 'tasks-template');
        mk(path.join(fakeRepo, 'templates/agent-file-template.md'), 'agent-file');
        mk(path.join(fakeRepo, 'memory/constitution.md'), 'constitution');
        mk(path.join(fakeRepo, 'scripts/create-new-feature.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/setup-plan.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/check-task-prerequisites.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/common.sh'), '');
        mk(path.join(fakeRepo, 'scripts/get-feature-paths.sh'), '');
        mk(path.join(fakeRepo, 'scripts/update-agent-context.sh'), '');
        execSync('git init && git add . && git -c user.name="T" -c user.email="t@e" commit -m init', { cwd: fakeRepo, stdio: 'pipe' });

        const target = path.join(tempDir, 'sdd-bak');
        fs.mkdirSync(path.join(target, 'templates'), { recursive: true });
        fs.writeFileSync(path.join(target, 'templates', 'plan-template.md'), 'DIFFERENT');

        execSync(`node bootstrap.js --sdd --targetFolder=${target}`, { stdio: 'pipe', env: { ...process.env, SPEC_KIT_REPO: fakeRepo } });

        expect(fs.existsSync(path.join(target, 'templates', 'plan-template.md.bak'))).toBe(true);
    });

    it('SDD smoke test: git clone → install → git init → /specify → /plan', () => {
        const fakeRepo = path.join(tempDir, 'fake-spec-kit-smoke');
        const mk = (p, content='') => { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, content); };
        mk(path.join(fakeRepo, '.claude/commands/specify.md'), 'specify');
        mk(path.join(fakeRepo, '.claude/commands/plan.md'), 'plan');
        mk(path.join(fakeRepo, '.claude/commands/tasks.md'), 'tasks');
        mk(path.join(fakeRepo, 'scripts/create-new-feature.sh'), `#!/usr/bin/env bash
set -e
REPO_ROOT=$(pwd)
SPECS_DIR="$REPO_ROOT/specs"
mkdir -p "$SPECS_DIR"
BRANCH_NAME="001-test-feature"
git checkout -b "$BRANCH_NAME" >/dev/null 2>&1 || git checkout "$BRANCH_NAME" >/dev/null 2>&1
FEATURE_DIR="$SPECS_DIR/$BRANCH_NAME"
mkdir -p "$FEATURE_DIR"
SPEC_FILE="$FEATURE_DIR/spec.md"
echo X > "$SPEC_FILE"
printf '{"BRANCH_NAME":"%s","SPEC_FILE":"%s"}\n' "$BRANCH_NAME" "$SPEC_FILE"
`);
        mk(path.join(fakeRepo, 'scripts/setup-plan.sh'), `#!/usr/bin/env bash
set -e
REPO_ROOT=$(pwd)
BRANCH=$(git rev-parse --abbrev-ref HEAD)
FEATURE_DIR="$REPO_ROOT/specs/$BRANCH"
mkdir -p "$FEATURE_DIR"
IMPL_PLAN="$FEATURE_DIR/plan.md"
echo PLAN > "$IMPL_PLAN"
printf '{"FEATURE_SPEC":"%s","IMPL_PLAN":"%s","SPECS_DIR":"%s","BRANCH":"%s"}\n' "$FEATURE_DIR/spec.md" "$IMPL_PLAN" "$FEATURE_DIR" "$BRANCH"
`);
        mk(path.join(fakeRepo, 'scripts/check-task-prerequisites.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/common.sh'), '');
        mk(path.join(fakeRepo, 'scripts/get-feature-paths.sh'), '');
        mk(path.join(fakeRepo, 'scripts/update-agent-context.sh'), '');
        mk(path.join(fakeRepo, 'templates/plan-template.md'), 'plan-template');
        mk(path.join(fakeRepo, 'templates/spec-template.md'), 'spec-template');
        mk(path.join(fakeRepo, 'templates/tasks-template.md'), 'tasks-template');
        mk(path.join(fakeRepo, 'templates/agent-file-template.md'), 'agent-file');
        mk(path.join(fakeRepo, 'memory/constitution.md'), 'constitution');
        execSync('git init && git add . && git -c user.name="T" -c user.email="t@e" commit -m init', { cwd: fakeRepo, stdio: 'pipe' });

        const target = path.join(tempDir, 'sdd-smoke');
        fs.mkdirSync(target, { recursive: true });

        execSync(`node bootstrap.js --sdd --targetFolder=${target}`, { stdio: 'pipe', env: { ...process.env, SPEC_KIT_REPO: fakeRepo } });

        // Init git and create initial commit to satisfy HEAD-based scripts
        execSync('git init', { cwd: target, stdio: 'pipe' });
        execSync('git -c user.name="Test" -c user.email="test@example.com" commit --allow-empty -m "init"', { cwd: target, stdio: 'pipe' });
        fs.writeFileSync(path.join(target, '.gitignore'), 'node_modules\n');
        execSync('git add . && git commit -m "init"', { cwd: target, stdio: 'pipe' });

        // Run /specify script
        const out = execSync('bash scripts/create-new-feature.sh --json "Sample SDD feature"', { cwd: target, stdio: 'pipe' }).toString();
        const created = JSON.parse(out);
        expect(created.BRANCH_NAME).toMatch(/^[0-9]{3}-/);
        expect(fs.existsSync(created.SPEC_FILE)).toBe(true);
        expect(created.SPEC_FILE).toContain(path.join(target, 'specs'));

        // Run /plan setup
        const out2 = execSync('bash scripts/setup-plan.sh --json', { cwd: target, stdio: 'pipe' }).toString();
        const setup = JSON.parse(out2);
        expect(setup.IMPL_PLAN).toContain(path.join(target, 'specs'));
        expect(fs.existsSync(setup.IMPL_PLAN)).toBe(true);
    });

    // SKIP(stale): asserts the legacy amazonq rule-file layout (ruleGlob +
    // ALWAYS_COPY_RULES under .amazonq/rules). The current packages-structure
    // installer deploys agents/hooks/output-styles instead — needs re-authoring.
    it.skip('always copies the tool rule and default rules in non-interactive mode', () => {
        const tool = 'amazonq';
        const config = TOOL_CONFIG[tool];
        const target = path.join(tempDir, tool);
        fs.mkdirSync(target, { recursive: true });

        const command = `node bootstrap.js --tool=${tool} --targetFolder=${target}`;
        execSync(command, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        const destDir = path.join(target, config.targetSubdir);
        expect(fs.existsSync(path.join(destDir, config.ruleGlob))).toBe(true);
        for (const rule of ALWAYS_COPY_RULES) {
            expect(fs.existsSync(path.join(destDir, rule))).toBe(true);
        }
    });

    it('deploys packages structure to antigravity home directory with template substitutions and setup-external.sh', () => {
        const tool = 'antigravity';
        const config = TOOL_CONFIG[tool];
        const mockHomeDir = path.join(tempDir, 'antigravity-home');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        const destDir = path.join(mockHomeDir, config.targetSubdir);

        const command = `node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`;
        execSync(command, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        expect(fs.existsSync(destDir)).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'GEMINI.md'))).toBe(true);

        // packages-structure deploy: skills + agents + utilities land in the tool home.
        expect(fs.existsSync(path.join(destDir, 'skills'))).toBe(true);
        const skillDirs = fs.readdirSync(path.join(destDir, 'skills'));
        expect(skillDirs.length).toBeGreaterThan(0);
        expect(fs.existsSync(path.join(destDir, 'agents'))).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'utils'))).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'hooks'))).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'output-styles'))).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'reflections'))).toBe(true);

        // settings.json is copied to .gemini folder
        expect(fs.existsSync(path.join(destDir, 'settings.json'))).toBe(true);

        // Template substitution: placeholders are resolved, paths interpolated.
        const geminiContent = fs.readFileSync(path.join(destDir, 'GEMINI.md'), 'utf8');
        expect(geminiContent).toContain('~/.gemini/skills/cost-aware-pipeline/SKILL.md');
        expect(geminiContent).not.toContain('{{TOOL_DIR}}');
        expect(geminiContent).not.toContain('{{HOME_TOOL_DIR}}');
        expect(geminiContent).not.toContain('{{TOOLKIT_RUNTIME}}');

        // Check that settings.local.json is excluded
        expect(fs.existsSync(path.join(destDir, 'settings.local.json'))).toBe(false);

        // Check setup-external.sh is generated with Claude plugins extraction and agent skills
        const setupExternalPath = path.join(destDir, 'setup-external.sh');
        expect(fs.existsSync(setupExternalPath)).toBe(true);
        const setupExternalContent = fs.readFileSync(setupExternalPath, 'utf8');
        expect(setupExternalContent).toContain('Installing Claude plugins...');
        expect(setupExternalContent).toContain('.gemini/skills');
        expect(setupExternalContent).toContain('Installing npx agent skills...');
        expect(setupExternalContent).toContain('Installing agent skills (git repos)...');
        expect(setupExternalContent).toContain('ui-ux-pro-max');
        expect(setupExternalContent).toContain('notebooklm');
        expect(setupExternalContent).toContain('fireworks-tech-graph');
        expect(setupExternalContent).toContain('antv-infographic');
        expect(setupExternalContent).toContain('stitch-skills');
        expect(setupExternalContent).toContain('mcporter');
        expect(setupExternalContent).toContain('graphify');
    });

    it('supports gemini as a backward-compatible alias for antigravity deployment', () => {
        const tool = 'gemini';
        const config = TOOL_CONFIG[tool];
        const mockHomeDir = path.join(tempDir, 'gemini-alias-home');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        const destDir = path.join(mockHomeDir, config.targetSubdir);

        const command = `node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`;
        execSync(command, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        expect(fs.existsSync(destDir)).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'GEMINI.md'))).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'skills'))).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'agents'))).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'setup-external.sh'))).toBe(true);
    });

    // SKIP(stale): asserts the legacy amazonq layout (mcp.json, AmazonQ.md
    // linked-files, commands/, session/) the packages-structure installer no
    // longer produces — needs re-authoring against the current amazonq deploy.
    it.skip('copies amazonq files with correct structure', () => {
        const tool = 'amazonq';
        const config = TOOL_CONFIG[tool];
        const target = path.join(tempDir, tool);
        fs.mkdirSync(target, { recursive: true });

        const command = `node bootstrap.js --tool=${tool} --targetFolder=${target}`;
        execSync(command, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        // Check rules directory
        const rulesDir = path.join(target, config.targetSubdir);
        expect(fs.existsSync(path.join(rulesDir, config.ruleGlob))).toBe(true);
        for (const rule of ALWAYS_COPY_RULES) {
            expect(fs.existsSync(path.join(rulesDir, rule))).toBe(true);
        }

        // Check .amazonq/rules directory structure (shared content is in rules dir)
        expect(fs.existsSync(path.join(rulesDir, 'commands'))).toBe(true);
        expect(fs.existsSync(path.join(rulesDir, 'templates'))).toBe(true);
        expect(fs.existsSync(path.join(rulesDir, 'session', 'current-session.yaml'))).toBe(true);

        // Check commands folder has files
        const commandsDir = path.join(rulesDir, 'commands');
        const commandFiles = fs.readdirSync(commandsDir);
        expect(commandFiles.length).toBeGreaterThan(0);
        expect(commandFiles.some(f => f.endsWith('.md'))).toBe(true);

        // Check that settings.local.json is excluded
        expect(fs.existsSync(path.join(rulesDir, 'settings.local.json'))).toBe(false);

        // Check AmazonQ.md in the rules directory
        expect(fs.existsSync(path.join(rulesDir, 'AmazonQ.md'))).toBe(true);

        // Check for the linked AmazonQ.md in the project root
        const rootAmazonQPath = path.join(target, 'AmazonQ.md');
        expect(fs.existsSync(rootAmazonQPath)).toBe(true);
        const rootAmazonQContent = fs.readFileSync(rootAmazonQPath, 'utf8');
        expect(rootAmazonQContent).toBe('@.amazonq/rules/AmazonQ.md');

        // Check mcp.json is copied to .amazonq folder
        expect(fs.existsSync(path.join(target, '.amazonq', 'mcp.json'))).toBe(true);
        const mcpContent = fs.readFileSync(path.join(target, '.amazonq', 'mcp.json'), 'utf8');
        const mcpConfig = JSON.parse(mcpContent);
        expect(mcpConfig.mcpServers).toBeDefined();
        expect(mcpConfig.mcpServers['container-use']).toBeDefined();

        // Check template substitution
        const amazonqContent = fs.readFileSync(path.join(rulesDir, 'AmazonQ.md'), 'utf8');
        expect(amazonqContent).toContain('.amazonq/session/current-session.yaml');
        expect(amazonqContent).not.toContain('{{TOOL_DIR}}');
    });

    it('claude-code copies to home directory with correct paths', () => {
        const tool = 'claude-code-4.5';
        const config = TOOL_CONFIG[tool];
        const mockHomeDir = path.join(tempDir, 'mock-home');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        const destDir = path.join(mockHomeDir, config.targetSubdir);

        const command = `node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`;
        execSync(command, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        expect(fs.existsSync(destDir)).toBe(true);
        expect(fs.existsSync(path.join(destDir, 'CLAUDE.md'))).toBe(true);

        // packages-structure deploy: skills + agents land in the tool home.
        expect(fs.existsSync(path.join(destDir, 'skills'))).toBe(true);
        const skillDirs = fs.readdirSync(path.join(destDir, 'skills'));
        expect(skillDirs.length).toBeGreaterThan(0);
        expect(fs.existsSync(path.join(destDir, 'agents'))).toBe(true);

        // Template substitution: placeholders are resolved, paths interpolated.
        const claudeContent = fs.readFileSync(path.join(destDir, 'CLAUDE.md'), 'utf8');
        expect(claudeContent).toContain('~/.claude/skills/cost-aware-pipeline/SKILL.md');
        expect(claudeContent).not.toContain('{{TOOL_DIR}}');
        expect(claudeContent).not.toContain('{{HOME_TOOL_DIR}}');

        // Check that settings.local.json is excluded
        expect(fs.existsSync(path.join(destDir, 'settings.local.json'))).toBe(false);
    });

    // SKIP(stale): the "only claude-code deploys agents" invariant is gone — the
    // packages-structure installer now deploys agents to amazonq (and others)
    // too, so the negative assertions no longer hold.
    it.skip('only copies agents folder for claude-code tool, not for other tools', () => {
        // Test that claude-code DOES copy agents folder
        const claudeCodeTool = 'claude-code-4.5';
        const claudeCodeConfig = TOOL_CONFIG[claudeCodeTool];
        const claudeCodeMockHomeDir = path.join(tempDir, 'claude-code-home');
        fs.mkdirSync(claudeCodeMockHomeDir, { recursive: true });
        const claudeCodeDestDir = path.join(claudeCodeMockHomeDir, claudeCodeConfig.targetSubdir);

        const claudeCodeCommand = `node bootstrap.js --tool=${claudeCodeTool} --homeDir=${claudeCodeMockHomeDir}`;
        execSync(claudeCodeCommand, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        // claude-code SHOULD have agents folder
        expect(fs.existsSync(path.join(claudeCodeDestDir, 'agents'))).toBe(true);
        // Check that agentmaker.md exists in agents folder
        expect(fs.existsSync(path.join(claudeCodeDestDir, 'agents', 'meta', 'agentmaker.md'))).toBe(true);

        // Test that gemini tool does NOT copy agents folder
        const geminiTool = 'gemini';
        const geminiConfig = TOOL_CONFIG[geminiTool];
        const geminiTarget = path.join(tempDir, 'gemini-test');
        fs.mkdirSync(geminiTarget, { recursive: true });

        const geminiCommand = `node bootstrap.js --tool=${geminiTool} --targetFolder=${geminiTarget}`;
        execSync(geminiCommand, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        const geminiDestDir = path.join(geminiTarget, geminiConfig.targetSubdir);
        // gemini should NOT have agents folder
        expect(fs.existsSync(path.join(geminiDestDir, 'agents'))).toBe(false);

        // Test that amazonq tool does NOT copy agents folder
        const amazonqTool = 'amazonq';
        const amazonqConfig = TOOL_CONFIG[amazonqTool];
        const amazonqTarget = path.join(tempDir, 'amazonq-test');
        fs.mkdirSync(amazonqTarget, { recursive: true });

        const amazonqCommand = `node bootstrap.js --tool=${amazonqTool} --targetFolder=${amazonqTarget}`;
        execSync(amazonqCommand, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        const amazonqDestDir = path.join(amazonqTarget, amazonqConfig.targetSubdir);
        // amazonq should NOT have agents folder  
        expect(fs.existsSync(path.join(amazonqDestDir, 'agents'))).toBe(false);
    });
});

// --- SDD (Spec-Driven Development) tests ---
describe('Spec-Driven Development (SDD) Setup', () => {
    const tempDir = path.join(__dirname, 'tmp-test-folder-sdd');
    beforeEach(() => {
        if (fs.existsSync(tempDir)) {
            fs.rmSync(tempDir, { recursive: true, force: true });
        }
        fs.mkdirSync(tempDir, { recursive: true });
    });

    afterAll(() => {
        if (fs.existsSync(tempDir)) {
            fs.rmSync(tempDir, { recursive: true, force: true });
        }
    });

    it('copies SDD assets using --sdd into a project folder (local fake repo)', () => {
        // build a minimal local fake repo to avoid network
        const fakeRepo = path.join(tempDir, 'fake-spec-kit-sdd');
        const mk = (p, content='') => { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, content); };
        mk(path.join(fakeRepo, '.claude/commands/specify.md'), 'specify');
        mk(path.join(fakeRepo, '.claude/commands/plan.md'), 'plan');
        mk(path.join(fakeRepo, '.claude/commands/tasks.md'), 'tasks');
        mk(path.join(fakeRepo, 'templates/plan-template.md'), 'plan-template');
        mk(path.join(fakeRepo, 'templates/spec-template.md'), 'spec-template');
        mk(path.join(fakeRepo, 'templates/tasks-template.md'), 'tasks-template');
        mk(path.join(fakeRepo, 'templates/agent-file-template.md'), 'agent-file');
        mk(path.join(fakeRepo, 'memory/constitution.md'), 'constitution');
        mk(path.join(fakeRepo, 'scripts/create-new-feature.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/setup-plan.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/check-task-prerequisites.sh'), '#!/usr/bin/env bash\necho {}');
        mk(path.join(fakeRepo, 'scripts/common.sh'), '');
        mk(path.join(fakeRepo, 'scripts/get-feature-paths.sh'), '');
        mk(path.join(fakeRepo, 'scripts/update-agent-context.sh'), '');
        execSync('git init && git add . && git -c user.name="T" -c user.email="t@e" commit -m init', { cwd: fakeRepo, stdio: 'pipe' });

        const target = path.join(tempDir, 'sdd-project');
        fs.mkdirSync(target, { recursive: true });

        const cmd = `node bootstrap.js --sdd --targetFolder=${target}`;
        execSync(cmd, { cwd: path.join(__dirname), stdio: 'pipe', env: { ...process.env, SPEC_KIT_REPO: fakeRepo } });

        // Verify core folders
        expect(fs.existsSync(path.join(target, '.claude', 'commands'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'scripts'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'templates'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'memory'))).toBe(true);

        // Verify key files (commands are namespaced with an `sdd-` prefix)
        expect(fs.existsSync(path.join(target, '.claude/commands/sdd-specify.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, '.claude/commands/sdd-plan.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, '.claude/commands/sdd-tasks.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'templates/spec-template.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'templates/plan-template.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'templates/tasks-template.md'))).toBe(true);
        expect(fs.existsSync(path.join(target, 'memory/constitution.md'))).toBe(true);

        // Script executability
        const script = path.join(target, 'scripts/create-new-feature.sh');
        const st = fs.statSync(script);
        expect(st.mode & 0o111).not.toBe(0);
    });

    // Full smoke coverage exists in the main suite; duplicated flow removed here to avoid redundancy.
});

describe('Live tool config is never overwritten (codex config.toml)', () => {
    const tempDir = path.join(__dirname, 'tmp-preserve-config-test');
    const tool = 'codex';
    const codexDir = (mockHomeDir) => path.join(mockHomeDir, TOOL_CONFIG[tool].targetSubdir);

    afterEach(() => {
        if (fs.existsSync(tempDir)) {
            fs.rmSync(tempDir, { recursive: true, force: true });
        }
    });

    const runBootstrap = (mockHomeDir) => {
        execSync(`node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`, {
            stdio: 'pipe',
            env: { ...process.env },
        });
    };

    it('preserves an existing config.toml and leaves a backup', () => {
        const mockHomeDir = path.join(tempDir, 'home-populated');
        const dest = path.join(codexDir(mockHomeDir), 'config.toml');
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        const live = 'model = "gpt-5.6-terra"\n\n[projects."/repo"]\ntrust_level = "trusted"\n';
        fs.writeFileSync(dest, live);

        runBootstrap(mockHomeDir);

        expect(fs.readFileSync(dest, 'utf8')).toBe(live);
        const backups = fs.readdirSync(codexDir(mockHomeDir))
            .filter(f => f.startsWith('config.toml.pre-bootstrap-backup-'));
        expect(backups).toHaveLength(1);
        expect(fs.readFileSync(path.join(codexDir(mockHomeDir), backups[0]), 'utf8')).toBe(live);
    });

    it('still deploys the repo baseline when no config.toml exists', () => {
        const mockHomeDir = path.join(tempDir, 'home-fresh');
        fs.mkdirSync(mockHomeDir, { recursive: true });

        runBootstrap(mockHomeDir);

        const dest = path.join(codexDir(mockHomeDir), 'config.toml');
        expect(fs.readFileSync(dest, 'utf8'))
            .toBe(fs.readFileSync(path.join(__dirname, 'codex', 'config.toml'), 'utf8'));
        expect(fs.readFileSync(dest, 'utf8')).toContain('model_verbosity = "low"');
        expect(fs.readFileSync(dest, 'utf8')).toContain('notifications = false');
    });
});

describe('Live tool config is never overwritten (claude settings.json)', () => {
    const tempDir = path.join(__dirname, 'tmp-preserve-settings-test');
    const tool = 'claude-code-4.5';
    const claudeDir = (mockHomeDir) => path.join(mockHomeDir, TOOL_CONFIG[tool].targetSubdir);

    afterEach(() => {
        if (fs.existsSync(tempDir)) {
            fs.rmSync(tempDir, { recursive: true, force: true });
        }
    });

    it('leaves no backup on a fresh install (does not guard its own writes)', () => {
        const mockHomeDir = path.join(tempDir, 'home-fresh');
        fs.mkdirSync(mockHomeDir, { recursive: true });

        execSync(`node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        const dest = claudeDir(mockHomeDir);
        expect(fs.existsSync(path.join(dest, 'settings.json'))).toBe(true);
        expect(fs.readdirSync(dest).filter(f => f.includes('pre-bootstrap-backup'))).toHaveLength(0);
    });

    it('keeps exactly one backup across repeated runs and none when unchanged', () => {
        const mockHomeDir = path.join(tempDir, 'home-repeat');
        const dest = claudeDir(mockHomeDir);
        fs.mkdirSync(dest, { recursive: true });
        fs.writeFileSync(path.join(dest, 'settings.json'), '{"statusLine":{"command":"agentpeek"}}');

        const run = () => execSync(`node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`, {
            stdio: 'pipe', env: { ...process.env },
        });
        run(); run(); run();

        expect(fs.readdirSync(dest).filter(f => f.startsWith('settings.json.pre-bootstrap-backup-')))
            .toHaveLength(1);

        // A copy identical to the repo baseline holds no live state worth keeping.
        fs.rmSync(path.join(dest, fs.readdirSync(dest).find(f => f.includes('pre-bootstrap-backup'))));
        fs.copyFileSync(path.join(__dirname, 'claude-code-4.5', 'settings.json'), path.join(dest, 'settings.json'));
        run();
        expect(fs.readdirSync(dest).filter(f => f.includes('pre-bootstrap-backup'))).toHaveLength(0);
    });

    it('preserves antigravity and gemini settings.json when locally modified', () => {
        const mockHomeDir = path.join(tempDir, 'home-antigravity');
        const geminiDir = path.join(mockHomeDir, TOOL_CONFIG.antigravity.targetSubdir);
        fs.mkdirSync(geminiDir, { recursive: true });
        fs.writeFileSync(path.join(geminiDir, 'settings.json'), '{"customMcp":true}');

        execSync(`node bootstrap.js --tool=antigravity --homeDir=${mockHomeDir}`, {
            stdio: 'pipe', env: { ...process.env },
        });

        // settings.json is guarded under PRESERVE_IF_EXISTS for antigravity/gemini
        expect(fs.readFileSync(path.join(geminiDir, 'settings.json'), 'utf8')).toBe('{"customMcp":true}');
        expect(fs.readdirSync(geminiDir).filter(f => f.startsWith('settings.json.pre-bootstrap-backup-'))).toHaveLength(1);
    });

    it('preserves a locally modified settings.json but still updates CLAUDE.md', () => {
        const mockHomeDir = path.join(tempDir, 'home');
        const dest = claudeDir(mockHomeDir);
        fs.mkdirSync(dest, { recursive: true });
        // e.g. AgentPeek rewrites statusLine in place after bootstrap ran
        const live = JSON.stringify({ statusLine: { command: 'agentpeek-statusline' } }, null, 2);
        fs.writeFileSync(path.join(dest, 'settings.json'), live);
        fs.writeFileSync(path.join(dest, 'CLAUDE.md'), 'stale instructions\n');

        execSync(`node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`, {
            stdio: 'pipe',
            env: { ...process.env },
        });

        expect(fs.readFileSync(path.join(dest, 'settings.json'), 'utf8')).toBe(live);
        expect(fs.readdirSync(dest).filter(f => f.startsWith('settings.json.pre-bootstrap-backup-')))
            .toHaveLength(1);
        // Agent instructions are repo-authored and MUST keep propagating.
        expect(fs.readFileSync(path.join(dest, 'CLAUDE.md'), 'utf8')).not.toBe('stale instructions\n');
    });
});

describe('Migrated plugin skills (godmode)', () => {
    const tempDir = path.join(__dirname, 'tmp-migrated-test');
    const tool = 'claude-code-4.5';

    afterEach(() => {
        if (fs.existsSync(tempDir)) {
            fs.rmSync(tempDir, { recursive: true, force: true });
        }
    });

    const runBootstrap = (mockHomeDir) => {
        execSync(`node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`, {
            stdio: 'pipe',
            env: { ...process.env },
        });
    };

    const seedStaleCopy = (mockHomeDir) => {
        const config = TOOL_CONFIG[tool];
        const dest = path.join(mockHomeDir, config.targetSubdir, 'skills', 'godmode');
        fs.cpSync(path.join(__dirname, 'plugins', 'godmode', 'skills', 'godmode'), dest, { recursive: true });
        return dest;
    };

    it('removes a pristine bootstrap-era godmode skill copy', () => {
        const mockHomeDir = path.join(tempDir, 'home-pristine');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        const stale = seedStaleCopy(mockHomeDir);
        runBootstrap(mockHomeDir);
        expect(fs.existsSync(stale)).toBe(false);
        const skillsDir = path.dirname(stale);
        const backups = fs.readdirSync(skillsDir).filter(d => d.includes('pre-plugin-backup'));
        expect(backups).toHaveLength(0);
    });

    it('backs up (never deletes) a locally edited godmode skill copy', () => {
        const mockHomeDir = path.join(tempDir, 'home-edited');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        const stale = seedStaleCopy(mockHomeDir);
        fs.appendFileSync(path.join(stale, 'SKILL.md'), '\n<!-- local learning: do not lose -->\n');
        runBootstrap(mockHomeDir);
        expect(fs.existsSync(stale)).toBe(false);
        const skillsDir = path.dirname(stale);
        const backups = fs.readdirSync(skillsDir).filter(d => d.startsWith('.godmode.pre-plugin-backup-'));
        expect(backups).toHaveLength(1);
        const backedUp = fs.readFileSync(path.join(skillsDir, backups[0], 'SKILL.md'), 'utf8');
        expect(backedUp).toContain('local learning: do not lose');
    });

    it('generates scoped, non-copying setup-external.sh lines for own plugins', () => {
        const mockHomeDir = path.join(tempDir, 'home-external');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        runBootstrap(mockHomeDir);
        const config = TOOL_CONFIG[tool];
        const scriptPath = path.join(mockHomeDir, config.targetSubdir, 'setup-external.sh');
        expect(fs.existsSync(scriptPath)).toBe(true);
        const script = fs.readFileSync(scriptPath, 'utf8');
        // own plugins are installed under the new id, scoped (never a bare name)
        expect(script).toContain('claude plugin install "$1@plugly-toolkit"');
        expect(script).toContain('update_registered godmode 1');
        // own-plugin skills are never flat-copied into ~/.claude/skills
        expect(script).not.toContain('cache/plugly-toolkit/godmode');
    });

    it('generates a registry-driven, failure-reporting upgrade for the pre-rename marketplace id', () => {
        const mockHomeDir = path.join(tempDir, 'home-legacy-marketplace');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        runBootstrap(mockHomeDir);
        const scriptPath = path.join(mockHomeDir, TOOL_CONFIG[tool].targetSubdir, 'setup-external.sh');
        const script = fs.readFileSync(scriptPath, 'utf8');
        // reads the active registry, validates its shape, never a hardcoded file
        expect(script).toContain('claude plugin list --json');
        expect(script).not.toContain('installed_plugins.json');
        expect(script).toContain('scopes.includes(p.scope)');   // ids and scopes are checked against supported values
        // refresh the registered marketplace, then update in place; the old id and the new id both
        expect(script).toContain('claude plugin marketplace update "$2"');
        expect(script).toContain('claude plugin update "$1@$2"');
        expect(script).toContain('refresh_update "$1" ainb-toolkit');
        expect(script).toContain('refresh_update "$1" plugly-toolkit');
        // every plugin the marketplace ships is handled; only the listed three may be installed
        for (const name of ['godmode', 'caveman-stats', 'illustration']) expect(script).toContain(`update_registered ${name} 1`);
        for (const name of ['orchestrate', 'demo', 'brag']) expect(script).toContain(`update_registered ${name} 0`);
        // failures are counted and fail the script instead of being swallowed
        expect(script).toContain('PLUGIN_FAILURES');
        expect(script).toMatch(/exit 1/);
        // recovery advice never tells anyone to uninstall first
        expect(script).not.toMatch(/claude plugin uninstall/);
        // the renamed marketplace is not pre-added for plugins that use the legacy branch
        expect(script).not.toMatch(/^claude plugin marketplace add stevengonsalvez\/plugly-toolkit 2>/m);
        // an empty id or scope is not a valid entry, and only an explicit "absent" (3) may lead to a fresh install
        expect(script).toContain('0:0|0:3|3:0|3:3');
        // the probe must PRINT its answer and exit cleanly; an exit code alone (a launcher that returns 3) is not "absent"
        expect(script).toContain('case "$out" in present) return 0 ;; absent) return 3 ;; *) return 2 ;; esac');
        // the real-CLI behaviour is proven by tests/plugin/e2e-legacy-upgrade.sh
        execSync(`bash -n ${JSON.stringify(scriptPath)}`);
    });

    it('fails generation instead of silently dropping plugins when the marketplace manifest is unreadable', () => {
        // An isolated fixture tree of symlinks to the real repo, so the shared source manifest is never touched.
        const fixture = (withManifest) => {
            const root = fs.mkdtempSync(path.join(tempDir, 'fixture dir-'));
            for (const entry of fs.readdirSync(__dirname)) {
                if (entry === '.git' || entry === '.claude-plugin') continue;
                fs.symlinkSync(path.join(__dirname, entry), path.join(root, entry));
            }
            fs.mkdirSync(path.join(root, '.claude-plugin'));
            for (const entry of fs.readdirSync(path.join(__dirname, '.claude-plugin'))) {
                if (entry === 'marketplace.json' && !withManifest) continue;
                fs.symlinkSync(path.join(__dirname, '.claude-plugin', entry), path.join(root, '.claude-plugin', entry));
            }
            return root;
        };
        // An argument array, never a shell string: the temp path may contain spaces or quotes.
        const run = (root, home) => execFileSync(process.execPath,
            ['--preserve-symlinks', '--preserve-symlinks-main', path.join(root, 'bootstrap.js'), `--tool=${tool}`, `--homeDir=${home}`],
            { stdio: 'pipe', env: { ...process.env } });
        const withHome = path.join(tempDir, 'home fixture with manifest');
        fs.mkdirSync(withHome, { recursive: true });
        run(fixture(true), withHome);                          // control: the isolation itself works
        expect(fs.existsSync(path.join(withHome, TOOL_CONFIG[tool].targetSubdir, 'setup-external.sh'))).toBe(true);
        const withoutHome = path.join(tempDir, 'home fixture no manifest');
        fs.mkdirSync(withoutHome, { recursive: true });
        let error;
        try { run(fixture(false), withoutHome); } catch (e) { error = e; }
        expect(error).toBeDefined();
        expect(String(error.stderr || error.message)).toMatch(/marketplace\.json is missing or unreadable/);
        expect(fs.existsSync(path.join(__dirname, '.claude-plugin', 'marketplace.json'))).toBe(true);
    });
});

describe('Ainb scoped Codex home (~/.agents-in-a-box/codex-home)', () => {
    const tempDir = path.join(__dirname, 'tmp-ainb-codex-home-test');
    const tool = 'codex';

    afterEach(() => {
        if (fs.existsSync(tempDir)) {
            fs.rmSync(tempDir, { recursive: true, force: true });
        }
    });

    const runBootstrap = (mockHomeDir) => {
        execSync(`node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`, {
            stdio: 'pipe',
            env: { ...process.env },
        });
    };

    const scopedHomeOf = (mockHomeDir) => path.join(mockHomeDir, '.agents-in-a-box', 'codex-home');
    const codexSkillsOf = (mockHomeDir) => path.join(mockHomeDir, TOOL_CONFIG[tool].targetSubdir, 'skills');

    // A skill bootstrap always deploys, used as the canary for reconciliation.
    const CANARY = 'interview';

    it('links bootstrap skills into a scoped home that has none yet', () => {
        const mockHomeDir = path.join(tempDir, 'home-initial');
        fs.mkdirSync(scopedHomeOf(mockHomeDir), { recursive: true });

        runBootstrap(mockHomeDir);

        const linked = path.join(scopedHomeOf(mockHomeDir), 'skills', CANARY);
        expect(fs.lstatSync(linked).isSymbolicLink()).toBe(true);
        expect(fs.realpathSync(linked)).toBe(fs.realpathSync(path.join(codexSkillsOf(mockHomeDir), CANARY)));
        expect(fs.existsSync(path.join(linked, 'SKILL.md'))).toBe(true);

        // Never the whole home or the whole skills dir.
        expect(fs.lstatSync(scopedHomeOf(mockHomeDir)).isSymbolicLink()).toBe(false);
        expect(fs.lstatSync(path.join(scopedHomeOf(mockHomeDir), 'skills')).isSymbolicLink()).toBe(false);
    });

    it('repairs an existing scoped home without touching its state', () => {
        const mockHomeDir = path.join(tempDir, 'home-repair');
        const scoped = scopedHomeOf(mockHomeDir);
        fs.mkdirSync(path.join(scoped, 'skills', '.system', 'ainb-internal'), { recursive: true });
        fs.writeFileSync(path.join(scoped, 'skills', '.system', 'ainb-internal', 'SKILL.md'), 'system\n');
        fs.writeFileSync(path.join(scoped, 'auth.json'), '{"scoped":"auth"}');
        fs.writeFileSync(path.join(scoped, 'installation_id'), 'ainb-install-id\n');
        fs.writeFileSync(path.join(scoped, 'remote_enrollment.json'), '{"enrolled":true}');
        fs.writeFileSync(path.join(scoped, 'threads.db'), 'sqlite-bytes');

        runBootstrap(mockHomeDir);

        expect(fs.lstatSync(path.join(scoped, 'skills', CANARY)).isSymbolicLink()).toBe(true);
        expect(fs.readFileSync(path.join(scoped, 'auth.json'), 'utf8')).toBe('{"scoped":"auth"}');
        expect(fs.readFileSync(path.join(scoped, 'installation_id'), 'utf8')).toBe('ainb-install-id\n');
        expect(fs.readFileSync(path.join(scoped, 'remote_enrollment.json'), 'utf8')).toBe('{"enrolled":true}');
        expect(fs.readFileSync(path.join(scoped, 'threads.db'), 'utf8')).toBe('sqlite-bytes');
        // .system is scoped-owned and must survive untouched.
        expect(fs.readFileSync(path.join(scoped, 'skills', '.system', 'ainb-internal', 'SKILL.md'), 'utf8')).toBe('system\n');
        // config.toml is never merged or created in the scoped home.
        expect(fs.existsSync(path.join(scoped, 'config.toml'))).toBe(false);
    });

    it('never replaces a colliding user-owned scoped skill with a symlink', () => {
        const mockHomeDir = path.join(tempDir, 'home-collision');
        const scoped = scopedHomeOf(mockHomeDir);
        const owned = path.join(scoped, 'skills', CANARY);
        fs.mkdirSync(owned, { recursive: true });
        fs.writeFileSync(path.join(owned, 'SKILL.md'), 'user-owned scoped variant\n');

        runBootstrap(mockHomeDir);

        expect(fs.lstatSync(owned).isSymbolicLink()).toBe(false);
        expect(fs.readFileSync(path.join(owned, 'SKILL.md'), 'utf8')).toBe('user-owned scoped variant\n');
    });

    it('preserves a dangling scoped symlink instead of relinking it', () => {
        const mockHomeDir = path.join(tempDir, 'home-dangling');
        const scoped = scopedHomeOf(mockHomeDir);
        const dest = path.join(scoped, 'skills', CANARY);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        // e.g. an ainb link to a target that is not mounted yet — still a
        // scoped entry someone else owns, so bootstrap must not delete it.
        const danglingTarget = path.join(mockHomeDir, 'not-mounted-yet', CANARY);
        fs.symlinkSync(danglingTarget, dest);

        runBootstrap(mockHomeDir);

        expect(fs.lstatSync(dest).isSymbolicLink()).toBe(true);
        expect(fs.readlinkSync(dest)).toBe(danglingTarget);
        expect(fs.existsSync(dest)).toBe(false);
    });

    it('reconciles skills that setup-external.sh installs after bootstrap', () => {
        const mockHomeDir = path.join(tempDir, 'home-external');
        fs.mkdirSync(scopedHomeOf(mockHomeDir), { recursive: true });

        runBootstrap(mockHomeDir);

        // setup-external.sh clones agent-skills into ~/.codex/skills long after
        // the in-run reconcile, so it must call back into bootstrap.
        const script = fs.readFileSync(
            path.join(mockHomeDir, TOOL_CONFIG[tool].targetSubdir, 'setup-external.sh'), 'utf8');
        expect(script).toContain('--reconcile-scoped-skills');

        // Simulate the clone, then run the callback the script emits.
        const lateSkill = path.join(codexSkillsOf(mockHomeDir), 'late-external-skill');
        fs.mkdirSync(lateSkill, { recursive: true });
        fs.writeFileSync(path.join(lateSkill, 'SKILL.md'), 'cloned by setup-external\n');

        execSync(`node bootstrap.js --reconcile-scoped-skills --homeDir=${mockHomeDir}`, {
            stdio: 'pipe', env: { ...process.env },
        });

        const linked = path.join(scopedHomeOf(mockHomeDir), 'skills', 'late-external-skill');
        expect(fs.lstatSync(linked).isSymbolicLink()).toBe(true);
        expect(fs.readFileSync(path.join(linked, 'SKILL.md'), 'utf8')).toBe('cloned by setup-external\n');
    });

    it('does not create a scoped home that ainb has not created yet', () => {
        const mockHomeDir = path.join(tempDir, 'home-absent');
        fs.mkdirSync(mockHomeDir, { recursive: true });

        runBootstrap(mockHomeDir);

        expect(fs.existsSync(path.join(mockHomeDir, '.agents-in-a-box'))).toBe(false);
    });
});

describe('setup-external.sh npx install list', () => {
    const tempDir = path.join(__dirname, 'tmp-npx-install-test');
    const yaml = require('js-yaml');

    beforeEach(() => {
        fs.rmSync(tempDir, { recursive: true, force: true });
        fs.mkdirSync(tempDir, { recursive: true });
    });

    afterEach(() => {
        fs.rmSync(tempDir, { recursive: true, force: true });
    });

    const generate = () => {
        const mockHomeDir = path.join(tempDir, 'home');
        fs.mkdirSync(mockHomeDir, { recursive: true });
        execSync(`node bootstrap.js --tool=claude-code-4.5 --homeDir=${mockHomeDir}`, {
            cwd: __dirname,
            stdio: 'pipe',
            env: { ...process.env },
        });
        const script = fs.readFileSync(
            path.join(mockHomeDir, '.claude', 'setup-external.sh'), 'utf8');
        return script.split('\n').filter(l => l.startsWith('npx '));
    };

    const npxEntries = () => yaml.load(
        fs.readFileSync(path.join(__dirname, 'external-dependencies.yaml'), 'utf8')
    )['npx-skills'].filter(e => !e['catalog-only']);

    it('never interpolates a missing repo into the command', () => {
        // Regression: entries with no `repo:` used to render as
        // `npx skills add undefined` on the project path.
        expect(generate().join('\n')).not.toContain('undefined');
    });

    it('installs add-skill-only entries instead of dropping them', () => {
        // Regression: an `install || repo` filter silently skipped every entry
        // that documents only a `source:`, so those packs never installed.
        const lines = generate();
        const addSkillOnly = npxEntries()
            .filter(e => !e.install && !e.repo && /^npx add-skill\b/.test(e.source || ''));
        expect(addSkillOnly.length).toBeGreaterThan(0);
        for (const e of addSkillOnly) {
            expect(lines).toContain(`npx add-skill ${e.name}`);
        }
    });

    it('emits exactly one command per installable manifest entry', () => {
        expect(generate()).toHaveLength(npxEntries().length);
    });

    it('keeps every generated command non-interactive', () => {
        // A command that prompts blocks setup-external.sh under ssh/CI, where
        // the surrounding `|| true` hides the failure.
        for (const line of generate().filter(l => l.startsWith('npx skills add'))) {
            expect(line).toContain('--yes');
        }
    });
});

describe('Third-party plugin skill flattening (flatten-skills)', () => {
    const tempDir = path.join(__dirname, 'tmp-flatten-skills-test');
    const yaml = require('js-yaml');

    beforeEach(() => {
        fs.rmSync(tempDir, { recursive: true, force: true });
        fs.mkdirSync(tempDir, { recursive: true });
    });

    afterEach(() => {
        fs.rmSync(tempDir, { recursive: true, force: true });
    });

    const setupScript = (tool, subdir) => {
        const home = path.join(tempDir, tool);
        fs.mkdirSync(home, { recursive: true });
        execSync(`node bootstrap.js --tool=${tool} --homeDir=${home}`,
            { cwd: __dirname, stdio: 'pipe', env: { ...process.env } });
        return fs.readFileSync(path.join(home, subdir, 'setup-external.sh'), 'utf8');
    };

    const plugins = () => yaml.load(fs.readFileSync(
        path.join(__dirname, 'external-dependencies.yaml'), 'utf8'))['claude-plugins'];

    it('installs an opted-out plugin but never copies its skills flat', () => {
        const optedOut = plugins().filter(p => p['flatten-skills'] === false);
        expect(optedOut.length).toBeGreaterThan(0);
        const script = setupScript('claude-code-4.5', '.claude');
        for (const p of optedOut) {
            const id = p.marketplace_id || `${p.name}-marketplace`;
            expect(script).toContain(`claude plugin install ${p.name}@${id}`);
            expect(script).not.toContain(`plugins/cache/${id}/${p.name}"/*/skills/*/`);
        }
    });

    it('still flattens third-party plugins that did not opt out', () => {
        const flattened = plugins().filter(p => !p['own-plugin'] && p['flatten-skills'] !== false);
        const script = setupScript('claude-code-4.5', '.claude');
        for (const p of flattened) {
            const id = p.marketplace_id || `${p.name}-marketplace`;
            expect(script).toContain(`plugins/cache/${id}/${p.name}"/*/skills/*/`);
        }
    });

    it('emits codex-skills install lines into the codex setup script', () => {
        const codexSkills = yaml.load(fs.readFileSync(
            path.join(__dirname, 'external-dependencies.yaml'), 'utf8'))['codex-skills'] || [];
        const script = setupScript('codex', '.codex');
        for (const s of codexSkills.filter(e => e.install)) {
            for (const line of s.install.trim().split('\n')) {
                expect(script).toContain(line.trim());
            }
        }
    });
});

describe('Antigravity CLI skills registration (config/skills.json)', () => {
    const tempDir = path.join(__dirname, 'tmp-agy-skills-test');

    beforeEach(() => {
        fs.rmSync(tempDir, { recursive: true, force: true });
        fs.mkdirSync(tempDir, { recursive: true });
    });

    afterEach(() => {
        fs.rmSync(tempDir, { recursive: true, force: true });
    });

    const run = (tool, mockHomeDir) => execSync(
        `node bootstrap.js --tool=${tool} --homeDir=${mockHomeDir}`,
        { cwd: __dirname, stdio: 'pipe', env: { ...process.env } });

    const configPath = (mockHomeDir) =>
        path.join(mockHomeDir, '.gemini', 'config', 'skills.json');

    it('registers the deployed skills tree, which agy does not discover on its own', () => {
        const home = path.join(tempDir, 'home');
        fs.mkdirSync(home, { recursive: true });
        run('antigravity', home);

        const cfg = JSON.parse(fs.readFileSync(configPath(home), 'utf8'));
        expect(cfg.entries.map(e => e.path))
            .toContain(path.join(home, '.gemini', 'skills'));
    });

    it('does not register ~/.agents/skills, which crowds out core skills in agy', () => {
        const home = path.join(tempDir, 'home-agents');
        fs.mkdirSync(path.join(home, '.agents', 'skills'), { recursive: true });
        run('antigravity', home);

        const paths = JSON.parse(fs.readFileSync(configPath(home), 'utf8'))
            .entries.map(e => e.path);
        expect(paths).toEqual([path.join(home, '.gemini', 'skills')]);
    });

    it('lists no directory that does not exist', () => {
        const home = path.join(tempDir, 'home-no-agents');
        fs.mkdirSync(home, { recursive: true });
        run('antigravity', home);

        for (const e of JSON.parse(fs.readFileSync(configPath(home), 'utf8')).entries) {
            expect(fs.existsSync(e.path)).toBe(true);
        }
    });

    it('never overwrites a user-authored skills.json', () => {
        const home = path.join(tempDir, 'home-existing');
        fs.mkdirSync(path.join(home, '.gemini', 'config'), { recursive: true });
        const mine = { entries: [{ path: '/somewhere/of/my/own' }] };
        fs.writeFileSync(configPath(home), JSON.stringify(mine));

        run('antigravity', home);

        expect(JSON.parse(fs.readFileSync(configPath(home), 'utf8'))).toEqual(mine);
    });

    it('applies to the gemini alias but not to claude-code-4.5', () => {
        const geminiHome = path.join(tempDir, 'home-gemini');
        fs.mkdirSync(geminiHome, { recursive: true });
        run('gemini', geminiHome);
        expect(fs.existsSync(configPath(geminiHome))).toBe(true);

        const claudeHome = path.join(tempDir, 'home-claude');
        fs.mkdirSync(claudeHome, { recursive: true });
        run('claude-code-4.5', claudeHome);
        expect(fs.existsSync(path.join(claudeHome, '.claude', 'config', 'skills.json'))).toBe(false);
    });
});
