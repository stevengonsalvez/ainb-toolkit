#!/usr/bin/env node

import inquirer from 'inquirer';
import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { readdirSync, statSync } from 'fs';
import yaml from 'js-yaml';
import os from 'os';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

// Live tool config that the MACHINE mutates after deploy: codex writes project
// trust levels, hook state and app-injected MCP servers into ~/.codex/config.toml;
// tools like AgentPeek rewrite statusLine in ~/.claude/settings.json. The repo
// copy is a baseline for a fresh machine, NEVER an authority over an existing
// one — deploying it over a populated file silently destroys real state.
//
// Keyed BY TOOL, not by bare basename.
// Live tool config that the MACHINE mutates after deploy: codex writes project
// trust levels, hook state and app-injected MCP servers into ~/.codex/config.toml;
// claude/antigravity rewrite or manage settings.json locally.
//
// CLAUDE.md/AGENTS.md are deliberately absent: they are repo-authored and must
// keep propagating out to every machine.
const PRESERVE_IF_EXISTS = {
    codex: new Set(['config.toml']),
    'claude-code-4.5': new Set(['settings.json', 'statusline.sh']),
    antigravity: new Set(['settings.json']),
    gemini: new Set(['settings.json']),
};

// Files this run authored. A fresh install writes settings.json through the
// copySettings path and then meets it again in toolSpecificFiles; without this
// the guard would "preserve" the file bootstrap itself just created, leaving a
// junk backup and telling a first-time user their settings were protected.
const writtenThisRun = new Set();

function topLevelDrift(destPath, sourcePath) {
    if (!destPath.endsWith('.json')) return '';
    try {
        const live = JSON.parse(fs.readFileSync(destPath, 'utf8'));
        const repo = JSON.parse(fs.readFileSync(sourcePath, 'utf8'));
        const differing = [...new Set([...Object.keys(repo), ...Object.keys(live)])]
            .filter(k => JSON.stringify(live[k]) !== JSON.stringify(repo[k]));
        return differing.length ? ` — differing keys: ${differing.join(', ')}` : '';
    } catch (e) {
        return '';
    }
}

// Returns true when the caller must NOT write destPath.
function preserveExistingConfig(tool, destPath, sourcePath) {
    const fileName = path.basename(destPath);
    const guarded = (PRESERVE_IF_EXISTS[tool] || new Set()).has(fileName);
    if (!guarded || !fs.existsSync(destPath)) return false;
    if (writtenThisRun.has(destPath)) return false;

    // Identical to the repo copy: there is no live state to protect, so let the
    // caller write and skip the backup. Otherwise every re-run of bootstrap —
    // which is the normal way to take an update — would deposit another full
    // copy of a file that can hold env vars and hook commands.
    try {
        if (sourcePath && fs.readFileSync(destPath, 'utf8') === fs.readFileSync(sourcePath, 'utf8')) {
            return false;
        }
    } catch (e) {
        // Unreadable — fall through to the safe path (preserve).
    }

    const stamp = new Date().toISOString().slice(0, 19).replace(/[-:T]/g, '');
    const backupPath = `${destPath}.pre-bootstrap-backup-${stamp}`;
    try {
        // Keep exactly one backup: the previous ones describe states already
        // superseded, and they pile up unbounded across routine re-runs.
        for (const stale of fs.readdirSync(path.dirname(destPath))) {
            if (stale.startsWith(`${fileName}.pre-bootstrap-backup-`)) {
                fs.rmSync(path.join(path.dirname(destPath), stale), { force: true });
            }
        }
        fs.copyFileSync(destPath, backupPath);
        console.log(`  ⚠ kept existing ${fileName}${topLevelDrift(destPath, sourcePath)}`);
        console.log(`    repo version NOT applied (backup: ${path.basename(backupPath)}); merge via /sync-learnings`);
    } catch (e) {
        // Backup failed — still refuse to overwrite. Skipping leaves the live
        // file intact, which is the whole point of the guard.
        console.log(`  ⚠ kept existing ${fileName} (backup failed: ${e.message}); repo version NOT applied`);
    }
    return true;
}

const TOOL_CONFIG = {
    cline: {
        ruleGlob: 'cline-rulestore-rule.md',
        ruleDir: 'cline',
        targetSubdir: '.clinerules',
    },
    roo: {
        ruleGlob: 'roo-rulestore-rule.md',
        ruleDir: 'roo',
        targetSubdir: '.roo/rules',
    },
    cursor: {
        ruleGlob: 'cursor-rulestore-rule.md',
        ruleDir: 'cursor',
        targetSubdir: '.cursor/rules',
    },
    claude: {
        ruleGlob: 'cursor-rulestore-rule.md',
        ruleDir: 'cursor',
        targetSubdir: '.claude/rules',
    },
    'claude-code-4.5': {
        ruleDir: '.',
        targetSubdir: '.claude',
        usePackagesStructure: true,
        externalDepTypes: ['claude-plugins', 'npx-skills', 'agent-skills'],
        packageMappings: {
            'skills': 'skills',
            'agents': 'agents',
            'utilities/utils': 'utils',
            'utilities/hooks': 'hooks',
            'utilities/output-styles': 'output-styles',
            'utilities/reflections': 'reflections'
        },
        // Tool-specific files still come from claude-code-4.5/
        toolSpecificFiles: [
            'claude-code-4.5/CLAUDE.md',
            'claude-code-4.5/settings.json',
            'claude-code-4.5/statusline.sh'
        ],
        excludeFiles: ['settings.local.json'],
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.sh': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.py': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.js': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.ts': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.json': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.yaml': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.yml': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.toml': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            }
        }
    },
    codex: {
        ruleDir: 'codex',
        targetSubdir: '.codex',
        usePackagesStructure: true,
        forceHomeInstall: true,
        copyClaudeMd: false,
        copySettings: false,
        externalDepTypes: ['npx-skills', 'codex-skills', 'agent-skills'],
        packageMappings: {
            'skills': 'skills',
            'utilities/reflections': 'reflections'
        },
        projectRootCopies: ['AGENTS.md'],
        toolSpecificFiles: ['codex/config.toml'],
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.sh': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.py': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.js': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.ts': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.json': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.yaml': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.yml': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            },
            '**/*.toml': {
                'TOOL_DIR': '.codex',
                'HOME_TOOL_DIR': '~/.codex'
            }
        }
    },
    copilot: {
        ruleDir: 'copilot',
        targetSubdir: '.copilot',
        usePackagesStructure: true,
        forceHomeInstall: true,
        copyClaudeMd: false,
        copySettings: false,
        externalDepTypes: ['npx-skills', 'copilot-skills', 'agent-skills'],
        packageMappings: {
            'skills': 'skills',
            'utilities/reflections': 'reflections'
        },
        projectRootCopies: ['AGENTS.md'],
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.sh': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.py': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.js': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.ts': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.json': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.yaml': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.yml': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            },
            '**/*.toml': {
                'TOOL_DIR': '.copilot',
                'HOME_TOOL_DIR': '~/.copilot'
            }
        }
    },
    'hermes-agent': {
        ruleDir: '.',
        targetSubdir: '.hermes',
        usePackagesStructure: true,
        forceHomeInstall: true,
        copyClaudeMd: false,
        copySettings: false,
        // Hermes reads skills from `~/.claude/skills/` via its own
        // `skills.external_dirs` config (see ~/.hermes/config.yaml), so any
        // skill installed for claude-code-4.5 is automatically discoverable
        // by hermes. To avoid redundant double-installs we keep
        // externalDepTypes empty here — entries that should reach hermes
        // simply need to apply to `claude`.
        externalDepTypes: [],
        packageMappings: {
            // Hermes uses nested skills/{category}/{skill-name}/SKILL.md layout.
            // Install toolkit skills under a 'toolkit/' category to avoid
            // collisions with hermes's native categories (apple, research, etc.)
            // and to clearly identify toolkit-owned skills.
            'skills': 'skills/toolkit'
        },
        templateSubstitutions: {
            '**/*.md':   { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.sh':   { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.py':   { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.js':   { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.ts':   { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.json': { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.yaml': { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.yml':  { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' },
            '**/*.toml': { 'TOOL_DIR': '.hermes', 'HOME_TOOL_DIR': '~/.hermes' }
        }
    },
    nanoclaw: {
        ruleDir: '.',
        targetSubdir: '.claude',  // SHARED target with claude-code-4.5 (nanoclaw is a claude-code fork)
        usePackagesStructure: true,
        forceHomeInstall: true,
        // nanoclaw uses the same directory as claude-code-4.5, so copy the same stuff
        externalDepTypes: ['npx-skills', 'agent-skills'],  // skip claude-plugins (nanoclaw syncs from container/)
        packageMappings: {
            'skills': 'skills',
            'agents': 'agents',
            'utilities/utils': 'utils',
            'utilities/hooks': 'hooks',
            'utilities/output-styles': 'output-styles',
            'utilities/reflections': 'reflections'
        },
        templateSubstitutions: {
            '**/*.md':   { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.sh':   { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.py':   { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.js':   { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.ts':   { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.json': { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.yaml': { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.yml':  { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' },
            '**/*.toml': { 'TOOL_DIR': '.claude', 'HOME_TOOL_DIR': '~/.claude' }
        }
    },
    'packages': {
        ruleDir: '.',
        targetSubdir: '.claude',
        copyEntireFolder: true,
        usePackagesStructure: true,
        packageMappings: {
            'skills': 'skills',
            'agents': 'agents',
            'utilities/utils': 'utils',
            'utilities/hooks': 'hooks',
            'utilities/output-styles': 'output-styles',
            'utilities/reflections': 'reflections'
        },
        excludeFiles: [],
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.sh': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.py': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.js': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.ts': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.json': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.yaml': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.yml': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            },
            '**/*.toml': {
                'TOOL_DIR': '.claude',
                'HOME_TOOL_DIR': '~/.claude'
            }
        }
    },
    antigravity: {
        ruleGlob: 'GEMINI.md',
        ruleDir: 'gemini',
        targetSubdir: '.gemini',
        usePackagesStructure: true,
        forceHomeInstall: true,
        // The Antigravity CLI (`agy`) reads global customizations from
        // ~/.gemini/config/, NOT from the ~/.gemini/skills tree deployed here,
        // so without this pointer it loads none of them. See writeAgySkillsConfig.
        agySkillsConfig: 'config/skills.json',
        copyClaudeMd: false,
        copySettings: false,
        externalDepTypes: ['claude-plugins', 'npx-skills', 'agent-skills'],
        packageMappings: {
            'skills': 'skills',
            'agents': 'agents',
            'utilities/utils': 'utils',
            'utilities/hooks': 'hooks',
            'utilities/output-styles': 'output-styles',
            'utilities/reflections': 'reflections'
        },
        toolSpecificFiles: ['gemini/GEMINI.md', 'gemini/settings.json'],
        excludeFiles: ['settings.local.json'],
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.sh': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.py': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.js': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.ts': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.json': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.yaml': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.yml': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.toml': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            }
        }
    },
    gemini: {
        ruleGlob: 'GEMINI.md',
        ruleDir: 'gemini',
        targetSubdir: '.gemini',
        usePackagesStructure: true,
        forceHomeInstall: true,
        // The Antigravity CLI (`agy`) reads global customizations from
        // ~/.gemini/config/, NOT from the ~/.gemini/skills tree deployed here,
        // so without this pointer it loads none of them. See writeAgySkillsConfig.
        agySkillsConfig: 'config/skills.json',
        copyClaudeMd: false,
        copySettings: false,
        externalDepTypes: ['claude-plugins', 'npx-skills', 'agent-skills'],
        packageMappings: {
            'skills': 'skills',
            'agents': 'agents',
            'utilities/utils': 'utils',
            'utilities/hooks': 'hooks',
            'utilities/output-styles': 'output-styles',
            'utilities/reflections': 'reflections'
        },
        toolSpecificFiles: ['gemini/GEMINI.md', 'gemini/settings.json'],
        excludeFiles: ['settings.local.json'],
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.sh': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.py': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.js': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.ts': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.json': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.yaml': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.yml': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            },
            '**/*.toml': {
                'TOOL_DIR': '.gemini',
                'HOME_TOOL_DIR': '~/.gemini',
                'TOOLKIT_RUNTIME': 'antigravity'
            }
        }
    },
    amazonq: {
        ruleGlob: 'q-rulestore-rule.md',
        ruleDir: 'amazonq',
        targetSubdir: '.amazonq/rules',
        mcpFile: 'amazonq/mcp.json',
        mcpTarget: '.amazonq/mcp.json',
        usePackagesStructure: true,
        packageMappings: {
            'skills': 'skills',
            'agents': 'agents',
            'utilities/hooks': 'hooks',
            'utilities/output-styles': 'output-styles',
            'utilities/reflections': 'reflections'
        },
        toolSpecificFiles: ['amazonq/AmazonQ.md'],
        specialCopies: [
            {
                source: 'amazonq/AmazonQ.md',
                dest: '.amazonq/rules/AmazonQ.md'
            }
        ],
        linkedFiles: [
            {
                source: 'amazonq/AmazonQ.md',
                linkName: 'AmazonQ.md'
            }
        ],
        excludeFiles: ['settings.local.json'],
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.amazonq',
                'HOME_TOOL_DIR': '.amazonq'
            },
            '**/*.sh': {
                'TOOL_DIR': '.amazonq',
                'HOME_TOOL_DIR': '.amazonq'
            },
            '**/*.py': {
                'TOOL_DIR': '.amazonq',
                'HOME_TOOL_DIR': '.amazonq'
            }
        }
    },
    clawdhub: {
        ruleDir: 'clawdhub',
        targetSubdir: 'skills',
        useClawdhubStructure: true,
        excludeFiles: ['_meta.json'],  // Don't copy auto-generated ClawdHub metadata
        templateSubstitutions: {
            '**/*.md': {
                'TOOL_DIR': '.clawdbot',
                'HOME_TOOL_DIR': '~/.clawdbot'
            }
        }
    },
};

// Maps internal tool IDs to canonical names used in applies-to fields of the manifest
const TOOL_CANONICAL_NAMES = {
    'claude-code-4.5': 'claude',
    'antigravity': 'antigravity',
    'gemini': 'antigravity',
};

const GENERAL_RULES_DIR = path.join(__dirname, 'general-rules');
const ALWAYS_COPY_RULES = [
    'rule-interpreter-rule.md',
    'rulestyle-rule.md',
];

// Point the Antigravity CLI (`agy`) at the skills this installer just deployed.
//
// `agy` discovers global customizations under ~/.gemini/config/ only, so the
// ~/.gemini/skills tree written here is invisible to it: a clean install still
// loads zero skills. Rather than relocate the tree (the Gemini CLI reads the
// default location, and a moved tree would break it), register the paths via
// the documented skills.json, which takes a list of directories to scan.
//
// Never overwrites an existing file; that one is the user's, and it may inherit
// from or exclude paths we know nothing about. Only the deployed tree is listed:
// adding ~/.agents/skills (npx global installs) as well pushed agy past its skill
// budget and it silently dropped core toolkit skills.
function writeAgySkillsConfig(destDir, relConfigPath) {
    const candidates = [path.join(destDir, 'skills')];
    const entries = candidates.filter(p => fs.existsSync(p)).map(p => ({ path: p }));
    if (entries.length === 0) return { written: false, reason: 'no skills directories to register' };

    const configPath = path.join(destDir, relConfigPath);
    if (fs.existsSync(configPath)) {
        return { written: false, reason: `kept existing ${relConfigPath}`, configPath };
    }
    fs.mkdirSync(path.dirname(configPath), { recursive: true });
    fs.writeFileSync(configPath, JSON.stringify({ entries }, null, 2) + '\n');
    return { written: true, configPath, entries };
}

// Build the install command for one npx-skills manifest entry, or null when the
// entry cannot be installed. Resolution order matches scripts/update-externals.sh:
// explicit `install:`, else the modern non-interactive `npx skills add <repo> --yes`,
// else the legacy `npx add-skill <name>` for entries that only carry a `source:`.
// Returning null (rather than interpolating an absent field) is what keeps
// `npx skills add undefined` out of the generated setup-external.sh.
function npxInstallCommand(skill) {
    if (!skill || skill['catalog-only']) return null;
    if (skill.install) return skill.install;
    if (skill.repo) return `npx skills add ${skill.repo} --yes`;
    if (typeof skill.source === 'string' && /^npx add-skill\b/.test(skill.source)) {
        return `npx add-skill ${skill.name}`;
    }
    return null;
}

// Discover available packages for interactive selection
function discoverPackages(packagesDir) {
    const packages = {
        skills: [],
        agentCategories: [],
        utilities: [],
        externalPlugins: [],
        npxSkills: []
    };

    // Read external dependencies manifest
    const manifestPath = path.join(packagesDir, 'external-dependencies.yaml');
    if (fs.existsSync(manifestPath)) {
        try {
            const manifestContent = fs.readFileSync(manifestPath, 'utf8');
            const manifest = yaml.load(manifestContent);

            // Claude plugins
            if (manifest['claude-plugins'] && Array.isArray(manifest['claude-plugins'])) {
                for (const plugin of manifest['claude-plugins']) {
                    packages.externalPlugins.push({
                        name: plugin.name,
                        marketplace: plugin.marketplace,
                        version: plugin.version || 'latest',
                        purpose: plugin.purpose || plugin.name,
                        install: plugin.install
                    });
                }
            }

            // npx skills
            if (manifest['npx-skills'] && Array.isArray(manifest['npx-skills']) && manifest['npx-skills'].length > 0) {
                for (const skill of manifest['npx-skills']) {
                    packages.npxSkills.push({
                        name: skill.name,
                        repo: skill.repo,
                        purpose: skill.purpose || skill.name,
                        install: skill.install,
                        source: skill.source,
                        'catalog-only': skill['catalog-only']
                    });
                }
            }
        } catch (err) {
            // Silently ignore manifest parse errors
        }
    }

    // Discover skills (each skill is individually selectable)
    const skillsDir = path.join(packagesDir, 'skills');
    if (fs.existsSync(skillsDir)) {
        const skillDirs = readdirSync(skillsDir).filter(f =>
            statSync(path.join(skillsDir, f)).isDirectory()
        );
        for (const skill of skillDirs) {
            const skillPath = path.join(skillsDir, skill);
            const skillMd = path.join(skillPath, 'SKILL.md');
            let description = skill;
            if (fs.existsSync(skillMd)) {
                const content = fs.readFileSync(skillMd, 'utf8');
                const descMatch = content.match(/description:\s*["']?([^"'\n]+)/);
                if (descMatch) description = descMatch[1].trim();
            }
            packages.skills.push({ name: skill, path: `skills/${skill}`, description });
        }
    }

    // Discover agent categories
    const agentsDir = path.join(packagesDir, 'agents');
    if (fs.existsSync(agentsDir)) {
        const categories = readdirSync(agentsDir).filter(f =>
            statSync(path.join(agentsDir, f)).isDirectory()
        );
        for (const cat of categories) {
            const catPath = path.join(agentsDir, cat);
            const agentFiles = readdirSync(catPath).filter(f => f.endsWith('.md'));
            packages.agentCategories.push({
                name: cat,
                path: `agents/${cat}`,
                count: agentFiles.length,
                agents: agentFiles.map(f => f.replace('.md', ''))
            });
        }
    }

    // Discover other utilities
    const utilityDirs = ['hooks', 'output-styles', 'reflections'];
    for (const util of utilityDirs) {
        const utilDir = path.join(packagesDir, 'utilities', util);
        if (fs.existsSync(utilDir)) {
            const files = readdirSync(utilDir);
            packages.utilities.push({ name: util, path: `utilities/${util}`, count: files.length });
        }
    }

    return packages;
}

// Build choices for interactive selection
function buildPackageChoices(packages) {
    const choices = [];

    // Skills section
    if (packages.skills.length > 0) {
        choices.push(new inquirer.Separator('─── Skills ───'));
        for (const skill of packages.skills) {
            choices.push({
                name: `${skill.name} - ${skill.description}`,
                value: { type: 'skill', name: skill.name, path: skill.path },
                checked: true
            });
        }
    }

    // Agent categories section
    if (packages.agentCategories.length > 0) {
        choices.push(new inquirer.Separator('─── Agents ───'));
        for (const cat of packages.agentCategories) {
            choices.push({
                name: `${cat.name} (${cat.count} agents: ${cat.agents.slice(0, 3).join(', ')}${cat.count > 3 ? '...' : ''})`,
                value: { type: 'agents', name: cat.name, path: cat.path },
                checked: true
            });
        }
    }

    // Utilities section
    if (packages.utilities.length > 0) {
        choices.push(new inquirer.Separator('─── Utilities ───'));
        for (const util of packages.utilities) {
            choices.push({
                name: `${util.name} (${util.count} files)`,
                value: { type: 'utility', name: util.name, path: util.path },
                checked: true
            });
        }
    }

    // External Claude plugins section
    if (packages.externalPlugins.length > 0) {
        choices.push(new inquirer.Separator('─── External Plugins (claude plugin) ───'));
        for (const plugin of packages.externalPlugins) {
            choices.push({
                name: `${plugin.name} - ${plugin.purpose} [${plugin.marketplace}]`,
                value: { type: 'external-plugin', name: plugin.name, marketplace: plugin.marketplace, install: plugin.install },
                checked: false  // External deps unchecked by default
            });
        }
    }

    // npx skills section
    if (packages.npxSkills.length > 0) {
        choices.push(new inquirer.Separator('─── npx Skills ───'));
        for (const skill of packages.npxSkills) {
            choices.push({
                name: `${skill.name} - ${skill.purpose} [${skill.repo}]`,
                value: { type: 'npx-skill', name: skill.name, repo: skill.repo, install: skill.install },
                checked: false  // External deps unchecked by default
            });
        }
    }

    return choices;
}

function getGeneralRuleFiles() {
    return readdirSync(GENERAL_RULES_DIR)
        .filter(f => f.endsWith('.md'))
        .filter(f => !ALWAYS_COPY_RULES.includes(f));
}

function parseFrontMatter(filePath) {
    const content = fs.readFileSync(filePath, 'utf8');
    const match = content.match(/^---([\s\S]*?)---/);
    if (!match) return {};
    try {
        return yaml.load(match[1]);
    } catch {
        return {};
    }
}

function isExternalSourcedSkill(skillDir) {
    const skillMd = path.join(skillDir, 'SKILL.md');
    if (!fs.existsSync(skillMd)) return false;
    const content = fs.readFileSync(skillMd, 'utf8');
    const match = content.match(/^---([\s\S]*?)---/);
    if (!match) return false;
    try {
        const fm = yaml.load(match[1]);
        return !!(fm && fm['external-source']);
    } catch { return false; }
}

function validateSkillFrontmatter(skillsDir) {
    const errors = [];

    function walk(dir) {
        const items = readdirSync(dir);
        for (const item of items) {
            const fullPath = path.join(dir, item);
            const isDirectory = statSync(fullPath).isDirectory();
            if (isDirectory) {
                walk(fullPath);
                continue;
            }
            if (item !== 'SKILL.md') {
                continue;
            }

            const content = fs.readFileSync(fullPath, 'utf8');
            const match = content.match(/^---([\s\S]*?)---/);
            if (!match) {
                errors.push(`${fullPath}: missing YAML frontmatter`);
                continue;
            }
            try {
                yaml.load(match[1]);
            } catch (err) {
                errors.push(`${fullPath}: ${err.message}`);
            }
        }
    }

    if (fs.existsSync(skillsDir)) {
        walk(skillsDir);
    }

    if (errors.length > 0) {
        const errorMessage = `Invalid SKILL.md YAML frontmatter:\n- ${errors.join('\n- ')}`;
        throw new Error(errorMessage);
    }
}

function showProgress(message, isComplete = false) {
    const greenCheck = '\x1b[32m✓\x1b[0m';
    
    if (isComplete) {
        console.log(`${greenCheck} ${message}`);
    } else {
        process.stdout.write(`⠋ ${message}...`);
    }
}

function completeProgress(message) {
    process.stdout.write('\r\x1b[K'); // Clear the line
    showProgress(message, true);
}

function substituteTemplate(content, substitutions) {
    let result = content;
    for (const [placeholder, value] of Object.entries(substitutions)) {
        const regex = new RegExp(`{{${placeholder}}}`, 'g');
        result = result.replace(regex, value);
    }
    return result;
}

function getEffectiveExcludeFiles(tool, config) {
    const excludeFiles = [...(config.excludeFiles || [])];

    // Exclude agents folder for all tools except claude-code-4.5
    if (tool !== 'claude-code-4.5') {
        excludeFiles.push('agents');
    }

    return excludeFiles;
}

function copyDirectoryRecursive(source, destination, excludeFiles = [], templateSubstitutions = {}) {
    const files = [];

    function shouldSkipItem(item, relativePath, isDirectory) {
        // Skip node_modules and logs directories
        if (isDirectory && (item === 'node_modules' || item === 'logs')) {
            return true;
        }

        // Skip build artifacts and lock files
        if (!isDirectory) {
            // Skip Bun build temp files
            if (item.startsWith('.') && item.includes('.bun-build')) {
                return true;
            }
            // Skip lock files in bin directories
            if (relativePath.includes('/bin/') && (item === 'bun.lockb' || item === 'bun.lock')) {
                return true;
            }
        }

        // Check explicit excludes
        return excludeFiles.some(excludeFile =>
            relativePath === excludeFile || item === excludeFile
        );
    }

    function getAllFiles(dir, basePath = '') {
        const items = readdirSync(dir);
        for (const item of items) {
            const fullPath = path.join(dir, item);
            const relativePath = path.join(basePath, item);
            const isDirectory = statSync(fullPath).isDirectory();

            if (shouldSkipItem(item, relativePath, isDirectory)) {
                continue;
            }

            if (isDirectory) {
                getAllFiles(fullPath, relativePath);
            } else {
                files.push({ source: fullPath, dest: path.join(destination, relativePath), fileName: item, relativePath: relativePath });
            }
        }
    }
    
    getAllFiles(source);
    
    for (const file of files) {
        const destDir = path.dirname(file.dest);
        fs.mkdirSync(destDir, { recursive: true });
        
        // Check if this file needs template substitution
        // Support both exact filename and relative path matching
        let substitutions = templateSubstitutions[file.fileName] || 
                            templateSubstitutions[file.relativePath] || 
                            (file.relativePath.endsWith('.md') ? templateSubstitutions['**/*.md'] : null);

        if (!substitutions) {
            for (const [pattern, patternSubs] of Object.entries(templateSubstitutions)) {
                if (pattern.startsWith('**/*.') && file.relativePath.endsWith(pattern.slice(4))) {
                    substitutions = patternSubs;
                    break;
                }
            }
        }
        
        if (substitutions) {
            let content = fs.readFileSync(file.source, 'utf8');
            content = substituteTemplate(content, substitutions);
            fs.writeFileSync(file.dest, content);
        } else {
            fs.copyFileSync(file.source, file.dest);
        }
    }
    
    return files.length;
}

// =============================================================================
// reflect-kb installer — replaces the legacy installLearningsCli flow.
// =============================================================================
//
// Strategy: install the reflect-kb Python package (lives at reflect-kb/ in
// this monorepo) globally via `uv tool install`, then run the per-harness
// adapter under plugins/reflect/adapters/<tool>/ to wire pointer SKILL.md
// files (and, for Claude only, a SessionStart hook) into the user's harness
// home dir.
//
// Source resolution (in priority order):
//   1. REFLECT_KB_SOURCE env var — local path or git URL (for dev iteration)
//   2. Clone github.com/stevengonsalvez/agents-in-a-box (subdirectory
//      reflect-kb) to a managed cache dir under
//      ~/.cache/ai-coder-rules/reflect-kb (created on first run, fast-
//      forwarded with `git pull` on subsequent runs)
//
// Idempotency: if `reflect --version` already reports the same version the
// source pyproject.toml advertises (and --force isn't set), the package
// install is skipped. The adapter is always run — it's cheap and idempotent
// itself, with a managed_by sentinel that refuses to clobber hand-edited
// pointer files.
//
// Failure modes:
//   - uv not on PATH: hard error with remediation message (don't silently
//     fall back; the toolkit doesn't have a pipx pattern elsewhere to mimic)
//   - uv tool install fails: hard error, surfacing stderr
//   - reflect --version smoke test fails: hard error
//   - adapter run fails: warn-and-continue — the package is installed and
//     usable from the CLI even if the harness wiring needs manual repair
//
// Returns {installed, skippedReason, adapter, version, errors, warnings} so
// the caller can render a single completeProgress line.

// reflect-kb now lives inside the agents-in-a-box monorepo at reflect-kb/.
// We clone the whole monorepo to the cache dir and install from the
// subdirectory. REFLECT_KB_SUBDIR pins which subdirectory holds the package.
const REFLECT_KB_REPO = 'https://github.com/stevengonsalvez/agents-in-a-box.git';
const REFLECT_KB_CACHE_DIR = path.join(os.homedir(), '.cache', 'ai-coder-rules', 'agents-in-a-box');
const REFLECT_KB_SUBDIR = 'reflect-kb';

// Map bootstrap tool slugs to the adapter directory under
// plugins/reflect/adapters/. Tools not in this map skip the
// adapter step (the package install still proceeds — the CLI works regardless).
const REFLECT_ADAPTER_BY_TOOL = {
    'claude-code-4.5': 'claude',
    'nanoclaw': 'claude', // nanoclaw shares the .claude home with claude-code-4.5
    'codex': 'codex',
    'copilot': 'copilot',
};

function findUv() {
    try {
        const out = execSync('command -v uv', { stdio: ['ignore', 'pipe', 'ignore'] });
        return out.toString().trim() || null;
    } catch (_) {
        return null;
    }
}

// Make sure ~/.local/bin (where `uv tool install` drops shims) is on PATH for
// both the current process AND future shells. Returns one of:
//   { changed: false, reason: 'already-on-path' | 'rc-already-patched' | ... }
//   { changed: true, rc, exportLine }            (rc file appended)
//   { changed: false, reason: 'unsupported-shell', shell }   (warn-and-continue)
//
// Current-process PATH is patched in-memory so the smoke test in installReflectKb
// can call the freshly-installed shim without requiring the user to source the
// rc file first.
function ensureLocalBinOnPath() {
    const localBin = path.join(os.homedir(), '.local', 'bin');
    if (!fs.existsSync(localBin)) {
        return { changed: false, reason: 'no-local-bin' };
    }

    const pathParts = (process.env.PATH || '').split(path.delimiter).map(p => p.replace(/\/$/, ''));
    const alreadyOnPath = pathParts.includes(localBin);

    // Always patch in-memory PATH so the smoke test below sees the shim.
    if (!alreadyOnPath) {
        process.env.PATH = `${localBin}${path.delimiter}${process.env.PATH || ''}`;
    }

    if (alreadyOnPath) {
        return { changed: false, reason: 'already-on-path' };
    }

    // Detect login shell + rc file. zsh and bash only — fish/nu/etc. need
    // syntax we don't want to guess; warn and keep going.
    const shell = process.env.SHELL || '';
    let rc;
    if (shell.endsWith('/zsh') || shell === 'zsh') {
        rc = path.join(os.homedir(), '.zshrc');
    } else if (shell.endsWith('/bash') || shell === 'bash') {
        rc = path.join(os.homedir(), '.bashrc');
    } else {
        return { changed: false, reason: 'unsupported-shell', shell };
    }

    const sentinel = '# ai-coder-rules bootstrap: ensure uv tool shims on PATH';
    const exportLine = 'export PATH="$HOME/.local/bin:$PATH"';
    const existing = fs.existsSync(rc) ? fs.readFileSync(rc, 'utf8') : '';
    if (existing.includes(sentinel) || existing.includes(exportLine)) {
        return { changed: false, reason: 'rc-already-patched', rc };
    }

    fs.appendFileSync(rc, `\n${sentinel}\n${exportLine}\n`);
    return { changed: true, rc, exportLine };
}

function getReflectInstalledVersion() {
    try {
        const out = execSync('reflect --version', { stdio: ['ignore', 'pipe', 'ignore'] });
        // Format: "reflect, version 2.0.0"
        const match = out.toString().match(/version\s+(\S+)/i);
        return match ? match[1] : out.toString().trim();
    } catch (_) {
        return null;
    }
}

// Read [project].version from pyproject.toml without a TOML parser dep —
// the file is small and the field shape is stable. Returns null if the file
// is missing or the field can't be located.
function readPyprojectVersion(sourceDir) {
    const pyproject = path.join(sourceDir, 'pyproject.toml');
    if (!fs.existsSync(pyproject)) return null;
    const text = fs.readFileSync(pyproject, 'utf8');
    // Match the first `version = "..."` after [project]; tolerate whitespace.
    const projectIdx = text.indexOf('[project]');
    if (projectIdx === -1) return null;
    const after = text.slice(projectIdx);
    const match = after.match(/^\s*version\s*=\s*["']([^"']+)["']/m);
    return match ? match[1] : null;
}

// Resolve the reflect-kb source. Returns {source, dir, kind} where kind is
// 'env-path' | 'env-git' | 'cache'. For git/cache sources, `dir` is a local
// path that's safe to read pyproject.toml from; for env-git URLs we still
// clone to the cache dir.
function resolveReflectKbSource() {
    const envSource = process.env.REFLECT_KB_SOURCE;
    if (envSource) {
        // Local path → use directly. Anything else → treat as git URL.
        if (envSource.startsWith('/') || envSource.startsWith('~') || envSource.startsWith('.')) {
            const expanded = envSource.replace(/^~/, os.homedir());
            return { source: expanded, dir: expanded, kind: 'env-path' };
        }
        // git URL — clone into cache, but to a separate subdir so it doesn't
        // collide with the default repo cache.
        const cacheDir = path.join(os.homedir(), '.cache', 'ai-coder-rules', 'reflect-kb-env');
        cloneOrUpdateGit(envSource, cacheDir);
        return { source: cacheDir, dir: cacheDir, kind: 'env-git' };
    }
    cloneOrUpdateGit(REFLECT_KB_REPO, REFLECT_KB_CACHE_DIR);
    const pkgDir = path.join(REFLECT_KB_CACHE_DIR, REFLECT_KB_SUBDIR);
    return { source: pkgDir, dir: pkgDir, kind: 'cache' };
}

function cloneOrUpdateGit(repoUrl, cloneDir) {
    fs.mkdirSync(path.dirname(cloneDir), { recursive: true });
    if (fs.existsSync(path.join(cloneDir, '.git'))) {
        // Fast-forward; tolerate offline failures (we still have a usable tree).
        try {
            execSync(`git -C ${JSON.stringify(cloneDir)} pull --ff-only`, { stdio: 'pipe' });
        } catch (err) {
            // Surface but don't abort — the existing checkout is still valid.
            console.log(`  ⚠ reflect-kb: git pull failed (${err.message.split('\n')[0]}); using existing checkout`);
        }
        return;
    }
    execSync(`git clone --depth 1 ${JSON.stringify(repoUrl)} ${JSON.stringify(cloneDir)}`, { stdio: 'pipe' });
}

async function installReflectKb(tool, options = {}) {
    const result = {
        installed: false,
        skippedReason: null,
        adapter: null,
        version: null,
        errors: [],
        warnings: [],
    };
    const force = !!options.force;

    // 1. uv must be on PATH. No silent fallback.
    const uvPath = findUv();
    if (!uvPath) {
        result.errors.push(
            'uv not found on PATH. reflect-kb requires uv. Install with: ' +
            'curl -LsSf https://astral.sh/uv/install.sh | sh'
        );
        return result;
    }

    // 2. Resolve source (env override or cached git clone).
    let sourceInfo;
    try {
        sourceInfo = resolveReflectKbSource();
    } catch (err) {
        result.errors.push(`failed to resolve reflect-kb source: ${err.message}`);
        return result;
    }
    const sourceVersion = readPyprojectVersion(sourceInfo.dir);

    // 3. Make sure ~/.local/bin is on PATH before we probe `reflect --version`.
    // Patches the running process and appends to ~/.zshrc / ~/.bashrc when
    // missing (so future shells inherit the fix). We do this BEFORE the
    // idempotency check too — otherwise a previously-installed shim is
    // invisible and we'd reinstall on every run with no PATH on the box.
    const pathFix = ensureLocalBinOnPath();
    if (pathFix.changed) {
        result.warnings.push(
            `appended PATH export to ${pathFix.rc}. Open a new shell or run ` +
            `'source ${pathFix.rc}' to pick it up.`
        );
    } else if (pathFix.reason === 'unsupported-shell') {
        result.warnings.push(
            `~/.local/bin not on PATH and shell '${pathFix.shell}' is not zsh/bash; ` +
            `add ~/.local/bin to PATH manually for your shell.`
        );
    }

    // 4. Idempotency: skip install only when installed version matches source.
    // If the source pyproject version is known and differs from the installed
    // CLI, we upgrade — this catches the 'bootstrap ran once, repo bumped
    // reflect-kb later, second bootstrap silently skipped' failure mode.
    const installedVersion = getReflectInstalledVersion();
    const versionsMatch = installedVersion && sourceVersion && installedVersion === sourceVersion;
    if (installedVersion && !force && versionsMatch) {
        result.skippedReason = `reflect ${installedVersion} already installed (matches source)`;
        result.version = installedVersion;
    } else {
        if (installedVersion && sourceVersion && !versionsMatch) {
            result.warnings.push(
                `upgrading reflect ${installedVersion} → ${sourceVersion} (source drift detected)`
            );
        }
        // 5. Install the package. The [graph] extra pulls heavy ML deps and is
        // mandatory — the recall/search workflow needs it.
        //
        // Pin Python: the [graph] extras drag in nano-graphrag → graspologic →
        // hyppo → numba → llvmlite, and llvmlite ships wheels lagging the
        // newest CPython by 1–2 minor versions. Without a pin, `uv tool
        // install` picks the user's system python (often 3.14+ on bleeding-
        // edge boxes) and the build dies on llvmlite. 3.13 is the known-good
        // version (matches the maintainer's working install) and has wheels
        // for every transitive dep. Override with REFLECT_KB_PYTHON if needed.
        const pythonPin = process.env.REFLECT_KB_PYTHON || '3.13';

        // Intel-macOS carve-out: torch 2.3+ dropped macosx_x86_64 wheels (ARM
        // only). The [graph] extra pulls sentence-transformers → torch, so it
        // can't resolve on Intel macs. Strict conditional fork — every other
        // platform (Apple Silicon, linux x86_64, linux arm64, Windows) takes
        // the unchanged [graph] path below. Intel macs get the slim base
        // install: `reflect add/search` still works via non-graph paths;
        // GraphRAG features are unavailable. Override with
        // REFLECT_KB_FORCE_GRAPH=1 to force-attempt the [graph] install
        // anyway (e.g. on Intel linux which is fine).
        const isIntelMac =
            process.platform === 'darwin' &&
            process.arch === 'x64' &&
            !process.env.REFLECT_KB_FORCE_GRAPH;
        const installSpec = isIntelMac
            ? `${sourceInfo.source}`
            : `${sourceInfo.source}[graph]`;
        if (isIntelMac) {
            result.warnings.push(
                'Intel macOS detected: installing reflect-kb WITHOUT [graph] extra ' +
                '(torch 2.3+ dropped Intel mac wheels). GraphRAG features unavailable; ' +
                'core capture/search still works. Override: REFLECT_KB_FORCE_GRAPH=1.'
            );
        }
        try {
            execSync(
                `uv tool install --force --python ${JSON.stringify(pythonPin)} ${JSON.stringify(installSpec)}`,
                { stdio: 'pipe' }
            );
            result.installed = true;
        } catch (err) {
            const stderr = err.stderr ? err.stderr.toString() : err.message;
            result.errors.push(`uv tool install failed: ${stderr.split('\n').slice(-5).join(' | ')}`);
            return result;
        }

        // 6. Smoke test — fail loudly if the CLI didn't land on PATH.
        const postInstallVersion = getReflectInstalledVersion();
        if (!postInstallVersion) {
            result.errors.push(
                'reflect --version did not run after install. Ensure ~/.local/bin is on PATH ' +
                '(uv tool install puts shims there by default).'
            );
            return result;
        }
        result.version = postInstallVersion;
    }

    // 6. Run the per-harness adapter for this tool. Adapter failures are
    // warnings, not errors — the package install above is the load-bearing
    // piece, and the adapter can be re-run by hand.
    const adapterSlug = REFLECT_ADAPTER_BY_TOOL[tool];
    if (!adapterSlug) {
        result.warnings.push(`no reflect adapter for tool '${tool}'; skipping adapter step`);
        return result;
    }
    // The reflect plugin stays in the agents-in-a-box monorepo at
    // plugins/reflect/ — it is NOT mirrored into plugly-toolkit (this repo).
    // resolveReflectKbSource() already clones the monorepo to fetch reflect-kb,
    // so source the adapter from that same checkout. For an env-path override,
    // the monorepo root is the parent of the supplied reflect-kb dir.
    const monorepoRoot = sourceInfo.kind === 'env-path'
        ? path.dirname(sourceInfo.dir)
        : REFLECT_KB_CACHE_DIR;
    const adapterScript = path.join(
        monorepoRoot,
        'plugins', 'reflect', 'adapters', adapterSlug, `${adapterSlug}_adapter.py`
    );
    if (!fs.existsSync(adapterScript)) {
        result.warnings.push(`adapter script missing: ${adapterScript}`);
        return result;
    }
    result.adapter = adapterSlug;

    try {
        execSync(`python3 ${JSON.stringify(adapterScript)} install`, { stdio: 'pipe' });
    } catch (err) {
        const stderr = err.stderr ? err.stderr.toString() : err.message;
        result.warnings.push(
            `adapter '${adapterSlug}' install failed: ${stderr.split('\n').slice(-5).join(' | ')}. ` +
            `Re-run manually: python3 ${adapterScript} install`
        );
    }

    return result;
}

async function handleSharedContentCopy(tool, config, targetFolder) {
    if (!targetFolder) {
        const answers = await inquirer.prompt([
            {
                type: 'input',
                name: 'targetFolder',
                message: 'Enter the target project folder:',
                validate: (input) => !!input.trim() || 'Folder name required',
            },
        ]);
        targetFolder = answers.targetFolder;
    }

    showProgress('Creating target directory');
    if (!fs.existsSync(targetFolder)) {
        fs.mkdirSync(targetFolder, { recursive: true });
        completeProgress(`Created folder: ${targetFolder}`);
    } else {
        completeProgress(`Using existing folder: ${targetFolder}`);
    }

    const destDir = path.join(targetFolder, config.targetSubdir);
    fs.mkdirSync(destDir, { recursive: true });

    // Copy shared content from claude-code
    showProgress('Copying shared content from claude-code');
    const sharedSourceDir = path.join(__dirname, config.sharedContentDir);
    
    const excludeFiles = getEffectiveExcludeFiles(tool, config);
    const sharedFilesCopied = copyDirectoryRecursive(sharedSourceDir, destDir, excludeFiles, config.templateSubstitutions || {});
    completeProgress(`Copied ${sharedFilesCopied} shared files`);

    // Copy tool-specific files
    showProgress('Copying tool-specific files');
    const toolSpecificPath = path.join(__dirname, config.ruleDir, config.ruleGlob);
    if (fs.existsSync(toolSpecificPath)) {
        // For GEMINI.md, copy CLAUDE.md and apply substitutions
        if (config.ruleGlob === 'GEMINI.md') {
            const claudePath = path.join(__dirname, 'claude-code-4.5', 'CLAUDE.md');
            let content = fs.readFileSync(claudePath, 'utf8');
            if (config.templateSubstitutions && config.templateSubstitutions['GEMINI.md']) {
                content = substituteTemplate(content, config.templateSubstitutions['GEMINI.md']);
            }
            fs.writeFileSync(path.join(destDir, config.ruleGlob), content);
        } else {
            fs.copyFileSync(toolSpecificPath, path.join(destDir, config.ruleGlob));
        }
        completeProgress('Copied tool-specific files');
    }

    // Copy always copy rules
    showProgress('Copying core rules');
    for (const rule of ALWAYS_COPY_RULES) {
        fs.copyFileSync(path.join(GENERAL_RULES_DIR, rule), path.join(destDir, rule));
    }
    completeProgress('Copied core rules');

    // Copy shared content to specific target if specified
    if (config.sharedContentTarget) {
        const targetDir = path.join(targetFolder, config.sharedContentTarget);
        showProgress(`Copying shared content to ${config.sharedContentTarget}`);
        const sharedSourceDir = path.join(__dirname, config.sharedContentDir);
        fs.mkdirSync(targetDir, { recursive: true });
        const excludeFiles = getEffectiveExcludeFiles(tool, config);
        const sharedFilesCopied = copyDirectoryRecursive(sharedSourceDir, targetDir, excludeFiles, config.templateSubstitutions || {});
        completeProgress(`Copied ${sharedFilesCopied} shared files to ${config.sharedContentTarget}`);
    }

    // Copy settings file to project directory if specified
    if (config.settingsFile) {
        showProgress('Copying settings file');
        const sourcePath = path.join(__dirname, config.settingsFile);
        const destPath = path.join(destDir, 'settings.json');
        
        if (fs.existsSync(sourcePath) && !preserveExistingConfig(tool, destPath, sourcePath)) {
            fs.copyFileSync(sourcePath, destPath);
            writtenThisRun.add(destPath);
            completeProgress('Copied settings file');
        }
    }

    // Copy MCP file to specified target if specified
    if (config.mcpFile && config.mcpTarget) {
        showProgress('Copying MCP configuration');
        const sourcePath = path.join(__dirname, config.mcpFile);
        const destPath = path.join(targetFolder, config.mcpTarget);
        
        if (fs.existsSync(sourcePath)) {
            fs.mkdirSync(path.dirname(destPath), { recursive: true });
            fs.copyFileSync(sourcePath, destPath);
            completeProgress(`Copied MCP config to ${config.mcpTarget}`);
        }
    }

    // Perform special file copies
    if (config.specialCopies) {
        showProgress('Performing special file copies');
        let specialFilesCopied = 0;
        for (const copy of config.specialCopies) {
            const sourcePath = path.join(__dirname, copy.source);
            const destPath = path.join(targetFolder, copy.dest);
            const fileName = path.basename(copy.source);

            if (fs.existsSync(sourcePath)) {
                fs.mkdirSync(path.dirname(destPath), { recursive: true });

                if (config.templateSubstitutions && config.templateSubstitutions[fileName]) {
                    let content = fs.readFileSync(sourcePath, 'utf8');
                    content = substituteTemplate(content, config.templateSubstitutions[fileName]);
                    fs.writeFileSync(destPath, content);
                } else {
                    fs.copyFileSync(sourcePath, destPath);
                }
                specialFilesCopied++;
            }
        }
        completeProgress(`Copied ${specialFilesCopied} special files`);
    }

    

    // Create linked files if they exist
    if (config.linkedFiles) {
        showProgress('Creating linked files');
        let linkedFilesCreated = 0;
        for (const link of config.linkedFiles) {
            const linkPath = path.join(targetFolder, link.linkName);
            const sourcePath = path.join(config.targetSubdir, link.source.split('/').pop());
            fs.writeFileSync(linkPath, `@${sourcePath}`);
            linkedFilesCreated++;
        }
        completeProgress(`Created ${linkedFilesCreated} linked files`);
    }

    console.log(`\n\x1b[32m🎉 ${tool} setup complete!\x1b[0m`);
    console.log(`Files copied to: ${destDir}`);
}

// Ainb runs its managed Codex app-server with CODEX_HOME pointed at
// ~/.agents-in-a-box/codex-home so remote enrollment, thread databases and
// server identity stay isolated from Codex Desktop (two app-servers sharing
// ~/.codex collide over persisted enrollment). Sharing the whole home — or the
// whole skills dir — via symlink reintroduces exactly that collision, so this
// reconciles ONLY the missing skills: one symlink per bootstrap-deployed skill.
//
// Anything already present in the scoped skills dir is left alone: a
// user-owned skill, `.system`, or an ainb-managed entry is never replaced. The
// rest of the scoped home (auth.json, databases, installation_id) is never
// touched. Skips entirely when the scoped home does not exist — ainb owns its
// creation, bootstrap only repairs one that is already there.
//
// Presence is decided by lstat, never existsSync: a dangling symlink is still
// a scoped entry someone else put there (an ainb link to a not-yet-mounted
// target, a user's own link) and deleting it is not bootstrap's call.
function lstatOrNull(p) {
    try {
        return fs.lstatSync(p);
    } catch (e) {
        return null;
    }
}

function reconcileAinbCodexSkills(homeDir, deployedSkillsDir) {
    const scopedHome = path.join(homeDir, '.agents-in-a-box', 'codex-home');
    if (!fs.existsSync(scopedHome) || !fs.existsSync(deployedSkillsDir)) return null;

    const scopedSkills = path.join(scopedHome, 'skills');
    const scopedSkillsEntry = lstatOrNull(scopedSkills);
    if (scopedSkillsEntry && scopedSkillsEntry.isSymbolicLink()) {
        // A whole-dir symlink means writes here land in the real ~/.codex.
        console.log(`  ⚠ ${scopedSkills} is a symlink; skipping scoped skill reconcile`);
        return null;
    }
    fs.mkdirSync(scopedSkills, { recursive: true });

    let linked = 0;
    let preserved = 0;
    for (const entry of fs.readdirSync(deployedSkillsDir, { withFileTypes: true })) {
        if (!entry.isDirectory() || entry.name.startsWith('.')) continue;
        const dest = path.join(scopedSkills, entry.name);
        if (lstatOrNull(dest)) { preserved++; continue; }
        try {
            fs.symlinkSync(path.join(deployedSkillsDir, entry.name), dest);
            linked++;
        } catch (e) {
            console.log(`  ⚠ could not link scoped skill ${entry.name} (${e.message})`);
        }
    }
    return { linked, preserved, scopedSkills };
}

async function handlePackagesStructureCopy(tool, config, overrideHomeDir = null, targetFolder = null, isNonInteractive = false, specifiedPackages = null) {
    let destDir;
    let displayPath;

    const shouldUseHome = !targetFolder || config.forceHomeInstall;
    if (!shouldUseHome) {
        destDir = path.join(targetFolder, config.targetSubdir);
        displayPath = path.join(targetFolder, config.targetSubdir);
    } else {
        const homeDir = overrideHomeDir || os.homedir();
        destDir = path.join(homeDir, config.targetSubdir);
        displayPath = `~/${config.targetSubdir}`;
    }

    // Flattened layout: skills/agents/utilities/workflows live at the repo
    // root in plugly-toolkit (the standalone home), so the package base IS
    // __dirname — there is no nested `packages/` directory anymore.
    const packagesDir = __dirname;
    let totalFilesCopied = 0;

    // Package selection for project installations (not home directory)
    let selectedPackagePaths = null;

    // If packages specified via CLI, use those
    if (!shouldUseHome && specifiedPackages) {
        selectedPackagePaths = new Set(specifiedPackages);
        console.log(`\n📦 Installing specified packages: ${specifiedPackages.join(', ')}\n`);
    }
    // Interactive package selection for project installations
    else if (!shouldUseHome && !isNonInteractive) {
        const availablePackages = discoverPackages(packagesDir);
        const choices = buildPackageChoices(availablePackages);

        console.log('\n📦 Select packages to install in your project:\n');
        const { selectedPackages } = await inquirer.prompt([
            {
                type: 'checkbox',
                name: 'selectedPackages',
                message: 'Use space to toggle, enter to confirm:',
                choices: choices,
                pageSize: 20
            }
        ]);

        // Build list of selected paths and external deps
        selectedPackagePaths = new Set();
        const selectedExternalDeps = [];

        for (const pkg of selectedPackages) {
            if (pkg.type === 'skill') {
                selectedPackagePaths.add(pkg.path);
            } else if (pkg.type === 'agents') {
                selectedPackagePaths.add(pkg.path);
            } else if (pkg.type === 'utility') {
                selectedPackagePaths.add(pkg.path);
            } else if (pkg.type === 'external-plugin' || pkg.type === 'npx-skill') {
                selectedExternalDeps.push(pkg);
            }
        }

        // Generate setup-external.sh if external deps were selected
        if (selectedExternalDeps.length > 0) {
            const scriptLines = [
                '#!/bin/bash',
                '# External dependencies for this project',
                '# Generated by create-rule.js',
                `# Run from project root: bash ${config.targetSubdir}/setup-external.sh`,
                '#',
                '# Plugins are installed at PROJECT scope (not user scope)',
                '# This avoids conflicts with user-level plugin installations',
                '',
                'set -e',
                '',
                '# Ensure we are in the project directory',
                'SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"',
                'PROJECT_DIR="$(dirname "$SCRIPT_DIR")"',
                'cd "$PROJECT_DIR"',
                ''
            ];

            const plugins = selectedExternalDeps.filter(d => d.type === 'external-plugin');
            const npxSkills = selectedExternalDeps.filter(d => d.type === 'npx-skill');

            if (plugins.length > 0) {
                scriptLines.push('echo "Installing Claude plugins (project scope)..."');
                scriptLines.push('');

                // Collect unique marketplaces
                const marketplaces = new Set();
                for (const plugin of plugins) {
                    if (plugin.marketplace) {
                        marketplaces.add(plugin.marketplace);
                    }
                }

                // Add marketplaces first (skip if already exists)
                for (const marketplace of marketplaces) {
                    scriptLines.push(`claude plugin marketplace add ${marketplace} 2>/dev/null || true`);
                }
                scriptLines.push('');

                // Install plugins at project scope
                for (const plugin of plugins) {
                    scriptLines.push(`claude plugin install ${plugin.name} --scope project`);
                }
                scriptLines.push('');
            }

            const npxCommands = npxSkills.map(npxInstallCommand).filter(Boolean);
            if (npxCommands.length > 0) {
                scriptLines.push('echo "Installing npx skills..."');
                scriptLines.push('');
                for (const cmd of npxCommands) {
                    scriptLines.push(cmd);
                }
                scriptLines.push('');
            }

            scriptLines.push('echo "✓ External dependencies installed!"');

            // Store for later writing (after destDir is created)
            config._externalDepsScript = scriptLines.join('\n');
            config._externalDepsCount = selectedExternalDeps.length;
        }

        if (selectedPackagePaths.size === 0 && selectedExternalDeps.length === 0) {
            console.log('\n⚠️  No packages selected. Only copying core files.\n');
        }
    }
    // Generate setup-external.sh for home directory installs (codex, copilot, claude-code-4.5)
    else if (shouldUseHome && config.externalDepTypes && config.externalDepTypes.length > 0) {
        const manifestPath = path.join(packagesDir, 'external-dependencies.yaml');
        if (fs.existsSync(manifestPath)) {
            try {
                const manifestContent = fs.readFileSync(manifestPath, 'utf8');
                const manifest = yaml.load(manifestContent);

                const applicableDeps = [];
                for (const depType of config.externalDepTypes) {
                    if (manifest[depType] && Array.isArray(manifest[depType])) {
                        for (const dep of manifest[depType]) {
                            applicableDeps.push({ ...dep, _depType: depType });
                        }
                    }
                }

                if (applicableDeps.length > 0) {
                    const toolName = tool;
                    const scriptLines = [
                        '#!/bin/bash',
                        `# External marketplace skills and plugins for ${toolName}`,
                        '# Generated by create-rule.js',
                        `# Run: bash ~/${config.targetSubdir}/setup-external.sh`,
                        '',
                        'set -e',
                        ''
                    ];

                    const claudePlugins = applicableDeps.filter(d => d._depType === 'claude-plugins');
                    const npxSkills = applicableDeps.filter(d => d._depType === 'npx-skills');
                    const agentSkills = applicableDeps.filter(d => d._depType === 'agent-skills');
                    const otherSkills = applicableDeps.filter(d => d._depType !== 'claude-plugins' && d._depType !== 'npx-skills' && d._depType !== 'agent-skills');

                    if (claudePlugins.length > 0) {
                        scriptLines.push('echo "Installing Claude plugins..."');
                        scriptLines.push('');
                        // Plugins whose marketplace was renamed are handled per plugin below, so a
                        // machine registered under the old id is not given a second registration.
                        const renamed = claudePlugins.filter(p => p.legacy_marketplace_id && p.legacy_marketplace_id !== p.marketplace_id);
                        const marketplaces = new Set(claudePlugins.filter(p => !renamed.includes(p)).map(p => p.marketplace).filter(Boolean));
                        for (const m of marketplaces) {
                            scriptLines.push(`claude plugin marketplace add ${m} 2>/dev/null || true`);
                        }
                        if (renamed.length > 0) {
                            const legacyId = renamed[0].legacy_marketplace_id;
                            const newId = renamed[0].marketplace_id;
                            // Every other plugin this marketplace ships is updated in place when it is
                            // already registered, and never installed by this script.
                            let shipped;
                            const manifestPath = path.join(__dirname, '.claude-plugin', 'marketplace.json');
                            try {
                                shipped = JSON.parse(fs.readFileSync(manifestPath, 'utf8'))
                                    .plugins.map(x => x.name).filter(n => !renamed.some(p => p.name === n));
                            } catch (e) {
                                // Dropping the update-only plugins silently would leave them stale forever.
                                throw Object.assign(new Error(`Cannot generate setup-external.sh: ${manifestPath} is missing or unreadable (${e.message})`), { generationFailure: true });
                            }
                            // The active registry (honours CLAUDE_CONFIG_DIR, lists every scope). An
                            // unreadable or unrecognised registry is a failure, never "not installed".
                            scriptLines.push('PLUGIN_FAILURES=0');
                            scriptLines.push('if ! PLUGIN_REGISTRY="$(claude plugin list --json)"; then');
                            scriptLines.push('  echo "ERROR: cannot read the Claude plugin registry; renamed plugins left unchanged" >&2');
                            scriptLines.push('  PLUGIN_REGISTRY=""; PLUGIN_FAILURES=$((PLUGIN_FAILURES + 1))');
                            scriptLines.push('fi');
                            scriptLines.push('# Prints exactly "present" or "absent" and exits 0 only after validating every registry entry;');
                            scriptLines.push('# returns 0 = installed (any non-session scope), 3 = absent, 2 = anything else (unreadable or malformed registry,');
                            scriptLines.push('# a probe that crashed, a launcher that exited without running it, unexpected output).');
                            scriptLines.push('plugin_registered() {');
                            scriptLines.push('  local out');
                            scriptLines.push('  [ -n "$PLUGIN_REGISTRY" ] || return 2');
                            scriptLines.push('  out="$(printf \'%s\' "$PLUGIN_REGISTRY" | node -e \'try{const l=JSON.parse(require("fs").readFileSync(0,"utf8"));const scopes=["user","project","local","managed","session"];const ok=p=>p&&typeof p.id==="string"&&/^[A-Za-z0-9][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9._-]*$/.test(p.id)&&scopes.includes(p.scope);if(!Array.isArray(l)||!l.every(ok))process.exit(2);console.log(l.some(p=>p.id===process.argv[1]&&p.scope!=="session")?"present":"absent")}catch(e){process.exit(2)}\' "$1")" || return 2');
                            scriptLines.push('  case "$out" in present) return 0 ;; absent) return 3 ;; *) return 2 ;; esac');
                            scriptLines.push('}');
                            scriptLines.push('# refresh each marketplace once, then update the plugin registered under it in place');
                            scriptLines.push('REFRESHED=" "');
                            scriptLines.push('refresh_update() {');
                            scriptLines.push('  case "$REFRESHED" in');
                            scriptLines.push('    *" $2 "*) ;;');
                            scriptLines.push('    *) claude plugin marketplace update "$2" \\');
                            scriptLines.push('         || { echo "ERROR: marketplace $2 did not refresh; $1 left unchanged. Rerun this script to retry (see README: Renamed from ainb-toolkit)" >&2; PLUGIN_FAILURES=$((PLUGIN_FAILURES + 1)); return 0; }');
                            scriptLines.push('       REFRESHED="$REFRESHED$2 " ;;');
                            scriptLines.push('  esac');
                            scriptLines.push('  claude plugin update "$1@$2" \\');
                            scriptLines.push('    || { echo "ERROR: $1@$2 did not update; your existing copy is untouched. Rerun this script to retry (see README: Renamed from ainb-toolkit)" >&2; PLUGIN_FAILURES=$((PLUGIN_FAILURES + 1)); }');
                            scriptLines.push('}');
                            scriptLines.push('# update_registered <plugin> <install-if-absent 0|1>');
                            scriptLines.push('update_registered() {');
                            scriptLines.push(`  local old=0 new=0 handled=0`);
                            scriptLines.push(`  plugin_registered "$1@${legacyId}" || old=$?`);
                            scriptLines.push(`  plugin_registered "$1@${newId}" || new=$?`);
                            scriptLines.push('  # only an explicit "absent" (3) on BOTH ids may lead to a fresh install');
                            scriptLines.push('  case "$old:$new" in');
                            scriptLines.push('    0:0|0:3|3:0|3:3) ;;');
                            scriptLines.push('    *) echo "ERROR: cannot tell whether $1 is installed (probe exit $old/$new); left unchanged" >&2; PLUGIN_FAILURES=$((PLUGIN_FAILURES + 1)); return 0 ;;');
                            scriptLines.push('  esac');
                            scriptLines.push(`  [ "$old" = 0 ] && { handled=1; refresh_update "$1" ${legacyId}; }`);
                            scriptLines.push(`  [ "$new" = 0 ] && { handled=1; refresh_update "$1" ${newId}; }`);
                            scriptLines.push('  if [ "$handled" = 0 ] && [ "$2" = 1 ]; then');
                            scriptLines.push(`    claude plugin marketplace add ${renamed[0].marketplace} && claude plugin install "$1@${newId}" && claude plugin update "$1@${newId}" \\`);
                            scriptLines.push(`      || { echo "ERROR: $1@${newId} did not install; rerun this script" >&2; PLUGIN_FAILURES=$((PLUGIN_FAILURES + 1)); }`);
                            scriptLines.push('  fi');
                            scriptLines.push('}');
                            for (const p of renamed) scriptLines.push(`update_registered ${p.name} 1`);
                            for (const name of shipped) scriptLines.push(`update_registered ${name} 0`);
                        }
                        scriptLines.push('');
                        for (const p of claudePlugins) {
                            if (renamed.includes(p)) continue;
                            // Scoped install: bare `plugin install <name>` is ambiguous across
                            // many registered marketplaces; update refreshes already-installed
                            // machines (install alone no-ops when present).
                            const mktId = p.marketplace_id || `${p.name}-marketplace`;
                            scriptLines.push(`claude plugin install ${p.name}@${mktId} || true`);
                            scriptLines.push(`claude plugin update ${p.name}@${mktId} || true`);
                        }
                        scriptLines.push('');
                        // Copy plugin skills into ~/.claude/skills/ so they're discoverable as slash commands
                        // Plugin installs put skills in ~/.claude/plugins/cache/<marketplace_id>/<name>/<version>/skills/
                        // but Claude Code only looks in ~/.claude/skills/ for user-invocable skills.
                        // Own plugins (own-plugin: true) are exempt: their skills live ONLY in the
                        // plugin install; a flat copy would resurrect the pre-plugin sync drift.
                        // `flatten-skills: false` opts a third-party plugin out too, for plugins
                        // whose skill names are generic (ask, reviewer) and would crowd the
                        // global namespace; they stay reachable as <plugin>:<skill>.
                        scriptLines.push('echo "Copying plugin skills to skills directory..."');
                        scriptLines.push(`mkdir -p "\${HOME}/${config.targetSubdir}/skills"`);
                        for (const p of claudePlugins.filter(x => !x['own-plugin'] && x['flatten-skills'] !== false)) {
                            const marketplaceId = p.marketplace_id || `${p.name}-marketplace`;
                            scriptLines.push(`for skill_dir in "\${HOME}/.claude/plugins/cache/${marketplaceId}/${p.name}"/*/skills/*/; do`);
                            scriptLines.push(`  if [ -d "$skill_dir" ] && [ -f "$skill_dir/SKILL.md" ]; then`);
                            scriptLines.push(`    skill_name=$(basename "$skill_dir")`);
                            scriptLines.push(`    if [ ! -d "\${HOME}/${config.targetSubdir}/skills/$skill_name" ]; then`);
                            scriptLines.push(`      cp -R "$skill_dir" "\${HOME}/${config.targetSubdir}/skills/$skill_name"`);
                            scriptLines.push(`      echo "  Copied plugin skill: $skill_name"`);
                            scriptLines.push(`    fi`);
                            scriptLines.push(`  fi`);
                            scriptLines.push(`done`);
                        }
                        scriptLines.push('');
                    }

                    if (npxSkills.length > 0) {
                        // Filter out catalog-only entries (aggregate bundles with
                        // no install command or repo — e.g. gws-skills, browserbase-skills).
                        // These live in the manifest for discoverability only.
                        // Entries with no install/repo/source resolve to null and are
                        // skipped; previously they were dropped by an install||repo
                        // filter, so add-skill-only packs never installed at all.
                        const installCommands = npxSkills.map(npxInstallCommand).filter(Boolean);
                        if (installCommands.length > 0) {
                            scriptLines.push('echo "Installing npx agent skills..."');
                            scriptLines.push('');
                            for (const cmd of installCommands) {
                                scriptLines.push(cmd);
                            }
                            scriptLines.push('');
                        }
                    }

                    // Filter agent-skills by applies-to field
                    // Use canonical name so e.g. 'claude-code-4.5' matches 'claude' in applies-to
                    // Skills with `catalog-only: true` are listed in the manifest for discoverability
                    // but never installed by bootstrap.
                    const canonicalToolName = TOOL_CANONICAL_NAMES[toolName] || toolName;
                    const relevantAgentSkills = agentSkills.filter(skill => {
                        if (skill['catalog-only']) return false;
                        // Safety: skip entries without a clone source (git repo).
                        // Some entries (e.g. clawhub/pip distributions) list only
                        // `source:` for documentation — they can't be git-cloned.
                        if (!skill.repo) return false;
                        if (!skill['applies-to']) return true;
                        return skill['applies-to'].includes(toolName) || skill['applies-to'].includes(canonicalToolName);
                    });

                    if (relevantAgentSkills.length > 0) {
                        scriptLines.push('echo "Installing agent skills (git repos)..."');
                        scriptLines.push('');
                        // Tools can override where external agent-skills are
                        // installed relative to targetSubdir. Default: `skills/`.
                        const externalSkillsPath = config.externalSkillsSubpath || 'skills';
                        for (const skill of relevantAgentSkills) {
                            const skillDir = `"\${HOME}/${config.targetSubdir}/${externalSkillsPath}/${skill.name}"`;
                            scriptLines.push(`# ${skill.name}${skill.purpose ? ' - ' + skill.purpose : ''}`);
                            scriptLines.push(`SKILL_DIR=${skillDir}`);
                            if (skill['multi-subpaths'] || skill['multi-subpath']) {
                                // Repo bundles multiple sibling skills under one or more subpaths.
                                // multi-subpaths: array of paths (new format — supports multiple plugin dirs)
                                // multi-subpath: string (legacy — single path, backward compat)
                                // Clone repo once, then for each subpath iterate SKILL.md-bearing
                                // child dirs and copy (overwriting stale) into externalSkillsDir/.
                                const subpaths = skill['multi-subpaths']
                                    ? (Array.isArray(skill['multi-subpaths']) ? skill['multi-subpaths'] : [skill['multi-subpaths']])
                                    : [skill['multi-subpath']];
                                const extBase = `"\${HOME}/${config.targetSubdir}/${externalSkillsPath}"`;
                                const bundleLabel = skill['multi-subpaths']
                                    ? `multi-subpaths: ${subpaths.join(', ')}`
                                    : `multi-subpath: ${skill['multi-subpath']}`;
                                scriptLines.push(`echo "  Installing ${skill.name} bundle (${bundleLabel})..."`);
                                scriptLines.push(`TMP_CLONE=$(mktemp -d)`);
                                scriptLines.push(`git clone --depth 1 ${skill.repo} "$TMP_CLONE/repo"`);
                                scriptLines.push(`mkdir -p ${extBase}`);
                                for (const sp of subpaths) {
                                    scriptLines.push(`for sub in "$TMP_CLONE/repo/${sp}"/*/; do`);
                                    scriptLines.push(`  sub_name=$(basename "$sub")`);
                                    scriptLines.push(`  if [ -f "$sub/SKILL.md" ]; then`);
                                    scriptLines.push(`    rm -rf ${extBase}/"$sub_name"`);
                                    scriptLines.push(`    mkdir -p ${extBase}/"$sub_name"`);
                                    scriptLines.push(`    cp -R "$sub"/. ${extBase}/"$sub_name"/`);
                                    scriptLines.push(`    echo "    Installed/updated $sub_name"`);
                                    scriptLines.push(`  fi`);
                                    scriptLines.push(`done`);
                                }
                                scriptLines.push(`rm -rf "$TMP_CLONE"`);
                            } else if (skill.subpath) {
                                // Repo contains the skill under a subdirectory. Clone to a temp
                                // location and copy just the subpath into the skill dir so the
                                // target ends up with SKILL.md at its root.
                                scriptLines.push(`if [ -d "\${SKILL_DIR}" ] && [ -f "\${SKILL_DIR}/SKILL.md" ]; then`);
                                scriptLines.push(`  echo "  ${skill.name} already installed (skipping)"`);
                                scriptLines.push(`else`);
                                scriptLines.push(`  echo "  Installing ${skill.name} (subpath: ${skill.subpath})..."`);
                                scriptLines.push(`  TMP_CLONE=$(mktemp -d)`);
                                scriptLines.push(`  git clone --depth 1 ${skill.repo} "$TMP_CLONE/repo"`);
                                scriptLines.push(`  mkdir -p "\${SKILL_DIR}"`);
                                scriptLines.push(`  cp -R "$TMP_CLONE/repo/${skill.subpath}/." "\${SKILL_DIR}/"`);
                                scriptLines.push(`  rm -rf "$TMP_CLONE"`);
                                scriptLines.push(`fi`);
                            } else {
                                scriptLines.push(`if [ -d "\${SKILL_DIR}/.git" ]; then`);
                                scriptLines.push(`  echo "  Updating ${skill.name}..."`);
                                scriptLines.push(`  git -C "\${SKILL_DIR}" pull --ff-only`);
                                scriptLines.push(`else`);
                                scriptLines.push(`  echo "  Installing ${skill.name}..."`);
                                scriptLines.push(`  mkdir -p "$(dirname "\${SKILL_DIR}")"`);
                                scriptLines.push(`  git clone ${skill.repo} "\${SKILL_DIR}"`);
                                scriptLines.push(`fi`);
                            }
                            scriptLines.push('');
                        }
                    }

                    if (otherSkills.length > 0) {
                        scriptLines.push('echo "Installing additional marketplace skills..."');
                        scriptLines.push('');
                        for (const s of otherSkills) {
                            if (s.install) scriptLines.push(s.install);
                        }
                        scriptLines.push('');
                    }

                    if (tool === 'codex') {
                        // These clones land in ~/.codex/skills only now, long after
                        // the in-run reconcile, so link the new arrivals into the
                        // Ainb scoped home rather than waiting for a re-bootstrap.
                        scriptLines.push('# Link newly installed skills into the Ainb scoped CODEX_HOME (no-op if absent)');
                        scriptLines.push(`node ${JSON.stringify(__filename)} --reconcile-scoped-skills || true`);
                        scriptLines.push('');
                    }

                    scriptLines.push('if [ "${PLUGIN_FAILURES:-0}" -ne 0 ]; then');
                    scriptLines.push('  echo "ERROR: ${PLUGIN_FAILURES} plugin step(s) failed; rerun this script to retry" >&2');
                    scriptLines.push('  exit 1');
                    scriptLines.push('fi');
                    scriptLines.push('echo "✓ External dependencies installed!"');
                    config._externalDepsScript = scriptLines.join('\n');
                    config._externalDepsCount = applicableDeps.length;
                }
            } catch (err) {
                if (err && err.generationFailure) throw err;   // never ship a script that silently omits plugins
                // Silently ignore manifest parse errors
            }
        }
    }

    showProgress(`Checking ${displayPath} directory`);
    if (!fs.existsSync(destDir)) {
        fs.mkdirSync(destDir, { recursive: true });
        completeProgress(`Created ${displayPath} directory`);
    } else {
        completeProgress(`Found ${displayPath} directory`);
    }

    if (config.validateSkillFrontmatter !== false && config.packageMappings && Object.prototype.hasOwnProperty.call(config.packageMappings, 'skills')) {
        showProgress('Validating SKILL.md frontmatter');
        try {
            validateSkillFrontmatter(path.join(packagesDir, 'skills'));
            completeProgress('Validated SKILL.md frontmatter');
        } catch (error) {
            completeProgress('SKILL.md frontmatter validation failed');
            throw error;
        }
    }

    // Copy using package mappings (filtered by selection if project install)
    for (const [source, target] of Object.entries(config.packageMappings)) {
        // If we have a selection, check if this source is selected
        if (selectedPackagePaths !== null) {
            // Check if this exact path or a parent path is selected
            const isSelected = [...selectedPackagePaths].some(sel => {
                // Exact match or source starts with selected path
                return source === sel || source.startsWith(sel + '/') || sel.startsWith(source + '/') || sel === source;
            });

            // Special handling for skills - copy individual skills
            if (source === 'skills') {
                const skillsSelected = [...selectedPackagePaths].filter(p => p.startsWith('skills/'));
                if (skillsSelected.length > 0) {
                    for (const skillPath of skillsSelected) {
                        const sourceDir = path.join(packagesDir, skillPath);
                        const skillName = skillPath.split('/')[1];
                        if (isExternalSourcedSkill(sourceDir)) {
                            continue; // Handled by setup-external.sh git clone
                        }
                        const targetDir = path.join(destDir, 'skills', skillName);
                        if (fs.existsSync(sourceDir)) {
                            showProgress(`Copying skill: ${skillName}`);
                            fs.mkdirSync(targetDir, { recursive: true });
                            const filesCopied = copyDirectoryRecursive(sourceDir, targetDir, config.excludeFiles || [], config.templateSubstitutions || {});
                            totalFilesCopied += filesCopied;
                            completeProgress(`Copied ${filesCopied} files from ${skillName}`);
                        }
                    }
                }
                continue; // Skip the default skills copy
            }

            // Special handling for agents - copy individual agent categories
            if (source === 'agents') {
                const agentsSelected = [...selectedPackagePaths].filter(p => p.startsWith('agents/'));
                if (agentsSelected.length > 0) {
                    for (const agentPath of agentsSelected) {
                        const sourceDir = path.join(packagesDir, agentPath);
                        const categoryName = agentPath.split('/')[1];
                        const targetDir = path.join(destDir, 'agents', categoryName);
                        if (fs.existsSync(sourceDir)) {
                            showProgress(`Copying agents: ${categoryName}`);
                            fs.mkdirSync(targetDir, { recursive: true });
                            const filesCopied = copyDirectoryRecursive(sourceDir, targetDir, config.excludeFiles || [], config.templateSubstitutions || {});
                            totalFilesCopied += filesCopied;
                            completeProgress(`Copied ${filesCopied} files from agents/${categoryName}`);
                        }
                    }
                }
                continue; // Skip the default agents copy
            }

            if (!isSelected) {
                continue; // Skip unselected packages
            }
        }

        const sourceDir = path.join(packagesDir, source);
        const targetDir = path.join(destDir, target);

        if (fs.existsSync(sourceDir)) {
            // For skills, copy individually so external-sourced skills can be skipped
            if (source === 'skills') {
                fs.mkdirSync(targetDir, { recursive: true });
                const skillDirs = readdirSync(sourceDir).filter(f =>
                    statSync(path.join(sourceDir, f)).isDirectory()
                );
                for (const skillName of skillDirs) {
                    const skillSrcDir = path.join(sourceDir, skillName);
                    if (isExternalSourcedSkill(skillSrcDir)) {
                        continue; // Handled by setup-external.sh git clone
                    }
                    showProgress(`Copying skill: ${skillName}`);
                    const skillDestDir = path.join(targetDir, skillName);
                    fs.mkdirSync(skillDestDir, { recursive: true });
                    const filesCopied = copyDirectoryRecursive(skillSrcDir, skillDestDir, config.excludeFiles || [], config.templateSubstitutions || {});
                    totalFilesCopied += filesCopied;
                    completeProgress(`Copied ${filesCopied} files from skills/${skillName}`);
                }
            } else {
                showProgress(`Copying ${source} to ${target}`);
                fs.mkdirSync(targetDir, { recursive: true });
                const filesCopied = copyDirectoryRecursive(sourceDir, targetDir, config.excludeFiles || [], config.templateSubstitutions || {});
                totalFilesCopied += filesCopied;
                completeProgress(`Copied ${filesCopied} files from ${source}`);
            }
        }
    }

    // Clean up stale commands and templates directories (deprecated - now skills)
    const staleCommandsDir = path.join(destDir, 'commands');
    const staleTemplatesDir = path.join(destDir, 'templates');
    const stalePromptsDir = path.join(destDir, 'prompts');
    for (const staleDir of [staleCommandsDir, staleTemplatesDir, stalePromptsDir]) {
        if (fs.existsSync(staleDir)) {
            fs.rmSync(staleDir, { recursive: true });
            console.log(`  Removed deprecated ${path.basename(staleDir)}/ directory`);
        }
    }

    // Skills migrated into first-class plugins (plugins/<name>/skills/<name>).
    // Bootstrap no longer syncs them; stale home copies are removed when
    // pristine. Diff-gated: a locally edited copy may hold unsynced /reflect
    // learnings and is preserved as a backup, NEVER deleted.
    const MIGRATED_TO_PLUGINS = ['godmode'];
    const normalizeForDiff = (content) => content
        .split(os.homedir()).join('$HOME')
        .replace(/\r\n/g, '\n')
        .split('\n').map(l => l.replace(/\s+$/, '')).join('\n')
        .replace(/\n+$/, '');
    const listFilesRecursive = (dir, base = dir) => {
        const out = [];
        for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
            const p = path.join(dir, e.name);
            if (e.isDirectory()) out.push(...listFilesRecursive(p, base));
            else out.push(path.relative(base, p));
        }
        return out.sort();
    };
    const dirsContentIdentical = (a, b) => {
        const fa = listFilesRecursive(a);
        if (fa.join('\n') !== listFilesRecursive(b).join('\n')) return false;
        return fa.every(rel =>
            normalizeForDiff(fs.readFileSync(path.join(a, rel), 'utf8')) ===
            normalizeForDiff(fs.readFileSync(path.join(b, rel), 'utf8')));
    };
    for (const migrated of MIGRATED_TO_PLUGINS) {
        const staleSkillDir = path.join(destDir, 'skills', migrated);
        if (!fs.existsSync(staleSkillDir)) continue;
        const pluginCopy = path.join(__dirname, 'plugins', migrated, 'skills', migrated);
        let identical = false;
        try {
            identical = fs.existsSync(pluginCopy) && dirsContentIdentical(staleSkillDir, pluginCopy);
        } catch (e) {
            identical = false;
        }
        // The mutation itself is wrapped too: a filesystem error here (locked
        // file, permission, race) must skip cleanup for this skill, never abort
        // the whole bootstrap run for the user. On any doubt we keep the home
        // copy — leaving a stale dir is recoverable; losing edits is not.
        try {
            if (identical) {
                fs.rmSync(staleSkillDir, { recursive: true, force: true });
                console.log(`  Removed stale skills/${migrated}/ (migrated to plugins/${migrated}; content pristine)`);
            } else {
                const stamp = new Date().toISOString().slice(0, 10).replace(/-/g, '');
                const backupDir = path.join(destDir, 'skills', `.${migrated}.pre-plugin-backup-${stamp}`);
                fs.rmSync(backupDir, { recursive: true, force: true });
                fs.renameSync(staleSkillDir, backupDir);
                console.log(`  ⚠ skills/${migrated}/ has local edits: preserved at ${backupDir}; reconcile via /sync-learnings v2`);
            }
        } catch (e) {
            console.log(`  ⚠ could not clean up stale skills/${migrated}/ (${e.message}); left in place, re-run bootstrap to retry`);
        }
    }

    // Ainb runs its managed Codex app-server under a scoped CODEX_HOME, so the
    // skills deployed above are invisible to it until they are reconciled in.
    if (tool === 'codex' && shouldUseHome) {
        const result = reconcileAinbCodexSkills(overrideHomeDir || os.homedir(), path.join(destDir, 'skills'));
        if (result) {
            console.log(`  Ainb scoped Codex home: linked ${result.linked} skills, preserved ${result.preserved} existing entries`);
        }
    }

    // Copy CLAUDE.md from claude-code-4.5 if it exists
    // Skip for project folder installations to avoid overwriting project-specific CLAUDE.md
    if (config.copyClaudeMd !== false && shouldUseHome) {
        const claudeMdSource = path.join(__dirname, 'claude-code-4.5', 'CLAUDE.md');
        if (fs.existsSync(claudeMdSource)) {
            showProgress('Copying CLAUDE.md');
            let content = fs.readFileSync(claudeMdSource, 'utf8');
            if (config.templateSubstitutions && config.templateSubstitutions['**/*.md']) {
                content = substituteTemplate(content, config.templateSubstitutions['**/*.md']);
            }
            fs.writeFileSync(path.join(destDir, 'CLAUDE.md'), content);
            totalFilesCopied++;
            completeProgress('Copied CLAUDE.md');
        }
    } else if (!shouldUseHome) {
        console.log('\x1b[33m⚠\x1b[0m  Skipping CLAUDE.md (project folder - won\'t overwrite existing)');
    }

    // Copy settings.json from claude-code-4.5 if it exists
    // Skip for project folder installations to avoid overwriting project-specific settings
    if (config.copySettings !== false && shouldUseHome) {
        const settingsSource = path.join(__dirname, 'claude-code-4.5', 'settings.json');
        const settingsDest = path.join(destDir, 'settings.json');
        if (fs.existsSync(settingsSource) && !preserveExistingConfig(tool, settingsDest, settingsSource)) {
            showProgress('Copying settings.json');
            fs.copyFileSync(settingsSource, settingsDest);
            writtenThisRun.add(settingsDest);
            totalFilesCopied++;
            completeProgress('Copied settings.json');
        }
    }

    if (config.toolSpecificFiles) {
        showProgress('Copying tool-specific files');
        let toolFilesCopied = 0;
        for (const toolFile of config.toolSpecificFiles) {
            const sourcePath = path.join(__dirname, toolFile);
            const fileName = path.basename(toolFile);
            const destPath = path.join(destDir, fileName);

            if (fs.existsSync(sourcePath)) {
                if (preserveExistingConfig(tool, destPath, sourcePath)) continue;

                const substitutions = (config.templateSubstitutions || {})[fileName] ||
                    (fileName.endsWith('.md') ? (config.templateSubstitutions || {})['**/*.md'] : null);

                if (substitutions) {
                    let content = fs.readFileSync(sourcePath, 'utf8');
                    content = substituteTemplate(content, substitutions);
                    fs.writeFileSync(destPath, content);
                } else {
                    fs.copyFileSync(sourcePath, destPath);
                }
                writtenThisRun.add(destPath);
                toolFilesCopied++;
            }
        }
        completeProgress(`Copied ${toolFilesCopied} tool-specific files`);
    }

    if (config.projectRootCopies) {
        const rootTarget = targetFolder || (config.forceHomeInstall ? destDir : null);
        if (rootTarget) {
            if (!fs.existsSync(rootTarget)) {
                fs.mkdirSync(rootTarget, { recursive: true });
            }
        }
        showProgress('Copying project root files');
        let rootFilesCopied = 0;
        for (const fileName of config.projectRootCopies) {
            const sourcePath = path.join(__dirname, config.ruleDir, fileName);
            if (!fs.existsSync(sourcePath) || !rootTarget) {
                continue;
            }
            const destPath = path.join(rootTarget, fileName);

            // Ensure parent directory exists (supports subdirectory paths like .github/copilot-instructions.md)
            fs.mkdirSync(path.dirname(destPath), { recursive: true });

            const substitutions = (config.templateSubstitutions || {})[fileName] ||
                (fileName.endsWith('.md') ? (config.templateSubstitutions || {})['**/*.md'] : null);

            if (substitutions) {
                let content = fs.readFileSync(sourcePath, 'utf8');
                content = substituteTemplate(content, substitutions);
                fs.writeFileSync(destPath, content);
            } else {
                fs.copyFileSync(sourcePath, destPath);
            }
            rootFilesCopied++;
        }
        completeProgress(`Copied ${rootFilesCopied} project root files`);
    }

    // Write setup-external.sh if external deps were selected
    if (config._externalDepsScript) {
        const scriptPath = path.join(destDir, 'setup-external.sh');
        showProgress('Generating setup-external.sh');
        fs.writeFileSync(scriptPath, config._externalDepsScript);
        fs.chmodSync(scriptPath, 0o755);
        completeProgress(`Generated setup-external.sh (${config._externalDepsCount} external deps)`);
    }

    // Register the deployed skills with the Antigravity CLI, which does not
    // read the default tree (see writeAgySkillsConfig).
    if (shouldUseHome && config.agySkillsConfig) {
        const result = writeAgySkillsConfig(destDir, config.agySkillsConfig);
        if (result.written) {
            console.log(`\x1b[32m✓\x1b[0m  Registered ${result.entries.length} skills path(s) for the Antigravity CLI in ${config.agySkillsConfig}`);
        } else if (result.configPath) {
            console.log(`\x1b[33m⚠\x1b[0m  ${result.reason}; verify it lists this install's skills directory`);
        }
    }

    // Deploy the reflect-kb package + per-harness adapter so ai-coder-rules
    // wires the canonical retrieval/learning CLI into the user's harness home
    // dir. Runs on every home-scoped tool install; idempotent (skips reinstall
    // if `reflect --version` already responds, and the adapter has its own
    // managed_by sentinel that refuses to clobber hand-edited files).
    if (shouldUseHome) {
        showProgress('Installing reflect-kb (universal retrieval CLI)');
        const reflectResult = await installReflectKb(tool);
        if (reflectResult.errors.length > 0) {
            // Hard errors (uv missing, install/smoke-test failure) — surface
            // and continue rather than abort the whole bootstrap; the rest of
            // the install is independent.
            completeProgress('reflect-kb install failed — see warnings below');
            for (const msg of reflectResult.errors) {
                console.log(`  ⚠ reflect-kb: ${msg}`);
            }
        } else {
            const versionStr = reflectResult.version ? ` v${reflectResult.version}` : '';
            const adapterStr = reflectResult.adapter ? `, adapter: ${reflectResult.adapter}` : '';
            const action = reflectResult.skippedReason
                ? `skipped (${reflectResult.skippedReason})`
                : `installed${versionStr}`;
            completeProgress(`reflect-kb ${action}${adapterStr}`);
        }
        for (const msg of reflectResult.warnings) {
            console.log(`  ⚠ reflect-kb: ${msg}`);
        }
    }

    console.log(`\n\x1b[32m🎉 packages setup complete!\x1b[0m`);
    console.log(`Files copied to: ${destDir} (${totalFilesCopied} files)`);
    console.log(`\nPackages structure installed. Components available:`);
    console.log(`  - Skills: ${destDir}/skills/`);
    console.log(`  - Agents: ${destDir}/agents/`);
    console.log(`  - Hooks: ${destDir}/hooks/`);
    console.log(`  - Utils: ${destDir}/utils/`);

    // Show external deps instructions if script was generated
    if (config._externalDepsScript) {
        console.log(`\n\x1b[33m📦 External dependencies:\x1b[0m`);
        console.log(`  Run: bash ${destDir}/setup-external.sh`);
    }
}

async function handleFullDirectoryCopy(tool, config, overrideHomeDir = null, targetFolder = null) {
    let destDir;
    let displayPath;
    
    const shouldUseHome = !targetFolder || config.forceHomeInstall;
    if (!shouldUseHome) {
        // If targetFolder is specified, use it instead of home directory
        destDir = path.join(targetFolder, config.targetSubdir);
        displayPath = path.join(targetFolder, config.targetSubdir);
        showProgress(`Checking ${displayPath} directory`);
    } else {
        // Default behavior - use home directory
        const homeDir = overrideHomeDir || os.homedir();
        destDir = path.join(homeDir, config.targetSubdir);
        displayPath = `~/${config.targetSubdir}`;
        showProgress(`Checking ${displayPath} directory`);
    }
    
    if (!fs.existsSync(destDir)) {
        fs.mkdirSync(destDir, { recursive: true });
        completeProgress(`Created ${displayPath} directory`);
    } else {
        completeProgress(`Found ${displayPath} directory`);
    }

    showProgress(`Copying ${config.ruleDir} contents`);
    const sourceDir = path.join(__dirname, config.ruleDir);
    const filesCopied = copyDirectoryRecursive(sourceDir, destDir, config.excludeFiles || [], config.templateSubstitutions || {});
    completeProgress(`Copied ${filesCopied} files to ${displayPath}`);

    if (targetFolder && config.projectRootCopies) {
        if (!fs.existsSync(targetFolder)) {
            fs.mkdirSync(targetFolder, { recursive: true });
        }
        showProgress('Copying project root files');
        let rootFilesCopied = 0;
        for (const fileName of config.projectRootCopies) {
            const sourcePath = path.join(__dirname, config.ruleDir, fileName);
            const destPath = path.join(targetFolder, fileName);
            if (!fs.existsSync(sourcePath)) {
                continue;
            }

            const substitutions = (config.templateSubstitutions || {})[fileName] ||
                (fileName.endsWith('.md') ? (config.templateSubstitutions || {})['**/*.md'] : null);

            if (substitutions) {
                let content = fs.readFileSync(sourcePath, 'utf8');
                content = substituteTemplate(content, substitutions);
                fs.writeFileSync(destPath, content);
            } else {
                fs.copyFileSync(sourcePath, destPath);
            }
            rootFilesCopied++;
        }
        completeProgress(`Copied ${rootFilesCopied} project root files`);
    }

    // Copy skills folder for claude-code-4.5
    if (tool === 'claude-code-4.5') {
        showProgress('Copying skills folder');
        const skillsSource = path.join(__dirname, config.ruleDir, 'skills');
        const skillsDest = path.join(destDir, 'skills');

        if (fs.existsSync(skillsSource)) {
            const skillsFiles = copyDirectoryRecursive(skillsSource, skillsDest, [], config.templateSubstitutions || {});
            completeProgress(`Copied ${skillsFiles} skill files`);
        }

        // Smart compilation for browser-tools in webapp-testing skill
        const browserToolsDir = path.join(skillsDest, 'webapp-testing', 'bin');
        const browserToolsTs = path.join(browserToolsDir, 'browser-tools.ts');
        const browserToolsBinary = path.join(browserToolsDir, 'browser-tools');
        const rebuildFlag = process.argv.includes('--rebuild');

        if (fs.existsSync(browserToolsTs)) {
            // For claude-code-4.5: compile the binary
            if (tool === 'claude-code-4.5') {
                let shouldCompile = rebuildFlag;

                if (!fs.existsSync(browserToolsBinary)) {
                    shouldCompile = true;
                    showProgress('browser-tools binary missing, compiling');
                } else if (!rebuildFlag) {
                    const tsStats = statSync(browserToolsTs);
                    const binaryStats = statSync(browserToolsBinary);
                    if (tsStats.mtime > binaryStats.mtime) {
                        shouldCompile = true;
                        showProgress('browser-tools.ts is newer, recompiling');
                    }
                }

                if (shouldCompile) {
                    try {
                        showProgress('Compiling browser-tools binary');
                        const { execSync } = await import('child_process');

                        // Try Bun first
                        try {
                            execSync('which bun', { stdio: 'pipe' });
                            execSync(
                                `cd "${browserToolsDir}" && bun install && bun build browser-tools.ts --compile --target bun --outfile browser-tools`,
                                { stdio: 'pipe' }
                            );
                            completeProgress('Compiled browser-tools with Bun');
                        } catch {
                            // Fallback to esbuild
                            try {
                                execSync('which esbuild', { stdio: 'pipe' });
                                execSync(
                                    `cd "${browserToolsDir}" && npm install && esbuild browser-tools.ts --bundle --platform=node --outfile=browser-tools.js`,
                                    { stdio: 'pipe' }
                                );
                                completeProgress('Compiled browser-tools with esbuild (JavaScript output)');
                            } catch {
                                completeProgress('Compilation failed, using existing binary if available');
                            }
                        }
                    } catch (error) {
                        completeProgress(`Compilation error: ${error.message}, using existing binary if available`);
                    }
                }
            }
        }
    }

    // Copy tool-specific files if they exist
    if (config.toolSpecificFiles) {
        showProgress('Copying tool-specific files');
        let toolFilesCopied = 0;
        for (const toolFile of config.toolSpecificFiles) {
            const sourcePath = path.join(__dirname, toolFile);
            const fileName = path.basename(toolFile);
            const destPath = path.join(destDir, fileName);

            if (fs.existsSync(sourcePath)) {
                if (preserveExistingConfig(tool, destPath, sourcePath)) continue;
                fs.copyFileSync(sourcePath, destPath);
                writtenThisRun.add(destPath);
                toolFilesCopied++;
            }
        }
        completeProgress(`Copied ${toolFilesCopied} tool-specific files`);
    }

    console.log(`\n\x1b[32m🎉 ${tool} setup complete!\x1b[0m`);
    console.log(`Files copied to: ${destDir}`);
}

// Discover available ClawdHub skills for interactive selection
function discoverClawdhubSkills(clawdhubDir) {
    const skills = [];

    if (!fs.existsSync(clawdhubDir)) {
        return skills;
    }

    const skillDirs = readdirSync(clawdhubDir).filter(f =>
        statSync(path.join(clawdhubDir, f)).isDirectory()
    );

    for (const skill of skillDirs) {
        const skillPath = path.join(clawdhubDir, skill);
        const skillMd = path.join(skillPath, 'SKILL.md');
        const skillJson = path.join(skillPath, 'skill.json');

        let description = skill;
        let version = 'unknown';

        // Try to get description from skill.json first
        if (fs.existsSync(skillJson)) {
            try {
                const json = JSON.parse(fs.readFileSync(skillJson, 'utf8'));
                if (json.description) description = json.description.split('.')[0]; // First sentence
                if (json.version) version = json.version;
            } catch {}
        }
        // Fallback to SKILL.md frontmatter
        else if (fs.existsSync(skillMd)) {
            const content = fs.readFileSync(skillMd, 'utf8');
            const descMatch = content.match(/description:\s*([^\n]+)/);
            if (descMatch) description = descMatch[1].trim().split('.')[0];
            const verMatch = content.match(/version:\s*["']?([^"'\n]+)/);
            if (verMatch) version = verMatch[1].trim();
        }

        skills.push({ name: skill, path: skill, description, version });
    }

    return skills;
}

async function handleClawdhubSkillsCopy(tool, config, targetFolder = null, isNonInteractive = false, specifiedSkills = null) {
    // Require target folder for ClawdHub skills
    if (!targetFolder) {
        const answers = await inquirer.prompt([
            {
                type: 'input',
                name: 'targetFolder',
                message: 'Enter the target workspace folder:',
                validate: (input) => !!input.trim() || 'Folder name required',
            },
        ]);
        targetFolder = answers.targetFolder;
    }

    const clawdhubDir = path.join(__dirname, config.ruleDir);
    const destDir = path.join(targetFolder, config.targetSubdir);
    let totalFilesCopied = 0;

    // Discover available skills
    const availableSkills = discoverClawdhubSkills(clawdhubDir);

    if (availableSkills.length === 0) {
        console.log('\\n⚠️  No ClawdHub skills found in clawdhub/ directory.\\n');
        return;
    }

    let selectedSkillPaths = null;

    // If skills specified via CLI, use those
    if (specifiedSkills) {
        selectedSkillPaths = new Set(specifiedSkills);
        console.log(`\\n📦 Installing specified skills: ${specifiedSkills.join(', ')}\\n`);
    }
    // Interactive skill selection
    else if (!isNonInteractive) {
        console.log('\\n🦞 Select ClawdHub skills to install:\\n');

        const choices = availableSkills.map(skill => ({
            name: `${skill.name} (v${skill.version}) - ${skill.description}`,
            value: skill.name,
            checked: true
        }));

        const { selectedSkills } = await inquirer.prompt([
            {
                type: 'checkbox',
                name: 'selectedSkills',
                message: 'Use space to toggle, enter to confirm:',
                choices: choices,
                pageSize: 15
            }
        ]);

        if (selectedSkills.length === 0) {
            console.log('\\n⚠️  No skills selected.\\n');
            return;
        }

        selectedSkillPaths = new Set(selectedSkills);
    }
    // Non-interactive: copy all skills
    else {
        selectedSkillPaths = new Set(availableSkills.map(s => s.name));
    }

    showProgress(`Checking ${destDir} directory`);
    if (!fs.existsSync(destDir)) {
        fs.mkdirSync(destDir, { recursive: true });
        completeProgress(`Created ${destDir} directory`);
    } else {
        completeProgress(`Found ${destDir} directory`);
    }

    // Copy each selected skill
    for (const skillName of selectedSkillPaths) {
        const sourceDir = path.join(clawdhubDir, skillName);
        const targetDir = path.join(destDir, skillName);

        if (!fs.existsSync(sourceDir)) {
            console.log(`\\x1b[33m⚠\\x1b[0m  Skill not found: ${skillName}`);
            continue;
        }

        showProgress(`Copying skill: ${skillName}`);
        fs.mkdirSync(targetDir, { recursive: true });
        const filesCopied = copyDirectoryRecursive(
            sourceDir,
            targetDir,
            config.excludeFiles || [],
            config.templateSubstitutions || {}
        );
        totalFilesCopied += filesCopied;
        completeProgress(`Copied ${filesCopied} files from ${skillName}`);
    }

    console.log(`\\n\\x1b[32m🦞 ClawdHub skills installed!\\x1b[0m`);
    console.log(`Skills copied to: ${destDir} (${totalFilesCopied} files)`);
    console.log(`\\nInstalled skills:`);
    for (const skillName of selectedSkillPaths) {
        console.log(`  - ${skillName}/`);
    }
    console.log(`\\nTo publish to ClawdHub, run: clawdhub publish ${destDir}/<skill-name>`);
}

// ---------------------------------------------------------------------------
// Verify mode: read-only integrity check of installed external skills.
// Compares manifest expectations against what's actually on disk in
// ~/.{tool}/skills/ (and configured external subpath). Never mutates.
// ---------------------------------------------------------------------------
function loadManifest() {
    const manifestPath = path.join(__dirname, 'external-dependencies.yaml');
    if (!fs.existsSync(manifestPath)) return null;
    try {
        return yaml.load(fs.readFileSync(manifestPath, 'utf8'));
    } catch {
        return null;
    }
}

function hasSkillMd(dir) {
    return fs.existsSync(path.join(dir, 'SKILL.md'));
}

function findNestedSkills(root) {
    // Walk subdirs up to reasonable depth to locate any SKILL.md locations.
    // Returns array of relative paths (relative to `root`) where SKILL.md exists.
    const results = [];
    function walk(dir, rel, depth) {
        if (depth > 4) return;
        let items;
        try { items = readdirSync(dir); } catch { return; }
        for (const item of items) {
            if (item === 'node_modules' || item === '.git') continue;
            const full = path.join(dir, item);
            let st;
            try { st = statSync(full); } catch { continue; }
            if (!st.isDirectory()) continue;
            if (hasSkillMd(full)) {
                results.push(path.join(rel, item));
            }
            walk(full, path.join(rel, item), depth + 1);
        }
    }
    if (fs.existsSync(root)) walk(root, '', 0);
    return results;
}

async function handleVerify(tool, overrideHomeDir) {
    const config = TOOL_CONFIG[tool];
    if (!config) {
        console.error(`Unknown tool: ${tool}`);
        process.exit(2);
    }

    const manifest = loadManifest();
    if (!manifest) {
        console.error('Could not load external-dependencies.yaml');
        process.exit(2);
    }

    const homeDir = overrideHomeDir || os.homedir();
    const toolHome = path.join(homeDir, config.targetSubdir);
    const canonicalToolName = TOOL_CANONICAL_NAMES[tool] || tool;
    const externalSkillsPath = config.externalSkillsSubpath || 'skills';
    const externalSkillsDir = path.join(toolHome, externalSkillsPath);
    const flatSkillsDir = path.join(toolHome, 'skills');

    const RESET = '\x1b[0m';
    const GREEN = '\x1b[32m';
    const RED = '\x1b[31m';
    const YELLOW = '\x1b[33m';
    const DIM = '\x1b[2m';
    const BOLD = '\x1b[1m';
    const ok = (s) => `${GREEN}✓${RESET} ${s}`;
    const bad = (s) => `${RED}✗${RESET} ${s}`;
    const warn = (s) => `${YELLOW}⚠${RESET} ${s}`;

    console.log(`${BOLD}Verifying ${tool}${RESET} (home: ${toolHome})`);
    console.log(`${DIM}canonical-name=${canonicalToolName}  external-skills-dir=${externalSkillsDir}${RESET}\n`);

    const expectedSkillDirs = new Set();
    let present = 0;
    let missing = 0;
    let partial = 0;

    // Determine which dep types this tool configures. If the tool has no
    // externalDepTypes configured, nothing is applicable.
    const depTypes = config.externalDepTypes || [];

    // ------ agent-skills ------
    const agentSkillsApplicable = [];
    if (depTypes.includes('agent-skills') && Array.isArray(manifest['agent-skills'])) {
        for (const skill of manifest['agent-skills']) {
            if (skill['catalog-only']) continue;
            if (!skill.repo) continue;
            const appliesTo = skill['applies-to'];
            if (appliesTo && !appliesTo.includes(tool) && !appliesTo.includes(canonicalToolName)) continue;
            agentSkillsApplicable.push(skill);
        }
    }

    if (agentSkillsApplicable.length > 0) {
        console.log(`${BOLD}agent-skills${RESET} (external git repos → ${externalSkillsPath}/)`);
        for (const skill of agentSkillsApplicable) {
            if (skill['multi-subpaths'] || skill['multi-subpath']) {
                // Multi-skill bundle: expect sibling dirs in externalSkillsDir.
                // Handles both multi-subpaths (array) and legacy multi-subpath (string).
                // Each declared sub-skill name comes from manifest `skills:` list if
                // present; otherwise we probe for any SKILL.md-bearing siblings.
                const declaredSubs = Array.isArray(skill.skills)
                    ? skill.skills.map(s => typeof s === 'string' ? s : Object.keys(s)[0])
                    : null;
                const bundleTop = path.join(externalSkillsDir, skill.name);
                // Check if sibling-flattened layout is present
                let siblingHits = [];
                let siblingMissing = [];
                if (declaredSubs) {
                    for (const sub of declaredSubs) {
                        const d = path.join(externalSkillsDir, sub);
                        expectedSkillDirs.add(sub);
                        if (hasSkillMd(d)) siblingHits.push(sub);
                        else siblingMissing.push(sub);
                    }
                } else {
                    // Fallback: scan externalSkillsDir for SKILL.md siblings produced by this bundle
                    // We can't reliably attribute siblings to bundles here; just check bundleTop.
                }
                expectedSkillDirs.add(skill.name);
                if (declaredSubs) {
                    if (siblingMissing.length === 0) {
                        console.log('  ' + ok(`${skill.name} (multi-subpath, ${siblingHits.length} sub-skills)`));
                        present++;
                    } else if (siblingHits.length > 0) {
                        console.log('  ' + warn(`${skill.name} partial: have ${siblingHits.length}/${declaredSubs.length}, missing: ${siblingMissing.join(', ')}`));
                        partial++;
                        missing++;
                    } else {
                        // Nothing flat. Check if raw nested layout exists (pre-fix state).
                        if (fs.existsSync(bundleTop)) {
                            const nested = findNestedSkills(bundleTop);
                            if (nested.length > 0) {
                                console.log('  ' + warn(`${skill.name} partial: raw-clone present, SKILL.md nested at ${nested.map(n => n).slice(0, 3).join(', ')}${nested.length > 3 ? '…' : ''} (multi-subpath flatten not applied)`));
                                partial++;
                                missing++;
                            } else {
                                console.log('  ' + bad(`${skill.name} MISSING: no sub-skills flat, no SKILL.md nested under ${bundleTop}`));
                                missing++;
                            }
                        } else {
                            console.log('  ' + bad(`${skill.name} MISSING: ${bundleTop} not found, no sub-skills flat`));
                            missing++;
                        }
                    }
                } else {
                    // No declared sub-skills — fall back to presence check at bundleTop
                    if (hasSkillMd(bundleTop)) {
                        console.log('  ' + ok(`${skill.name} (multi-subpath, root SKILL.md)`));
                        present++;
                    } else {
                        console.log('  ' + bad(`${skill.name} MISSING (no declared sub-skills, no root SKILL.md at ${bundleTop})`));
                        missing++;
                    }
                }
            } else {
                // Single-skill git clone: expect SKILL.md at externalSkillsDir/<name>/
                // For `subpath:` entries, the install copies <subpath>/. into <name>/ so
                // SKILL.md should still be at the root of <name>/.
                const skillDir = path.join(externalSkillsDir, skill.name);
                expectedSkillDirs.add(skill.name);
                if (hasSkillMd(skillDir)) {
                    console.log('  ' + ok(`${skill.name}`));
                    present++;
                } else if (fs.existsSync(skillDir)) {
                    // Present but no SKILL.md at root — likely packaging quirk
                    const nested = findNestedSkills(skillDir);
                    if (nested.length > 0) {
                        console.log('  ' + warn(`${skill.name} partial: dir exists but no root SKILL.md; nested SKILL.md at ${nested.slice(0, 3).join(', ')}${nested.length > 3 ? '…' : ''}`));
                        partial++;
                        missing++;
                    } else {
                        console.log('  ' + bad(`${skill.name} MISSING: ${skillDir} exists but has no SKILL.md anywhere`));
                        missing++;
                    }
                } else {
                    console.log('  ' + bad(`${skill.name} MISSING: ${skillDir} does not exist`));
                    missing++;
                }
            }
        }
        console.log('');
    }

    // ------ npx-skills ------
    // Expected post-mirror location: flatSkillsDir/<name>/SKILL.md
    // (Pre-mirror, they live at ~/.agents/skills/<N>/ or cwd/.agents/skills/)
    const npxApplicable = [];
    if (depTypes.includes('npx-skills') && Array.isArray(manifest['npx-skills'])) {
        for (const s of manifest['npx-skills']) {
            if (s['catalog-only']) continue;
            if (!s.install && !s.repo) continue; // skip pure-catalog entries
            npxApplicable.push(s);
        }
    }

    if (npxApplicable.length > 0) {
        console.log(`${BOLD}npx-skills${RESET} (mirrored into ${config.targetSubdir}/skills/)`);
        for (const s of npxApplicable) {
            // Collect expected sub-skill names: manifest may declare them in `skills:`
            const declaredSubs = Array.isArray(s.skills)
                ? s.skills.map(x => typeof x === 'string' ? x : Object.keys(x)[0])
                : null;
            if (declaredSubs && declaredSubs.length > 0) {
                const hits = [];
                const misses = [];
                for (const sub of declaredSubs) {
                    expectedSkillDirs.add(sub);
                    if (hasSkillMd(path.join(flatSkillsDir, sub))) hits.push(sub);
                    else misses.push(sub);
                }
                expectedSkillDirs.add(s.name);
                if (misses.length === 0) {
                    console.log('  ' + ok(`${s.name} bundle (${hits.length} sub-skills)`));
                    present++;
                } else if (hits.length > 0) {
                    console.log('  ' + warn(`${s.name} bundle partial: have ${hits.length}/${declaredSubs.length}, missing: ${misses.slice(0, 5).join(', ')}${misses.length > 5 ? '…' : ''}`));
                    partial++;
                    missing++;
                } else {
                    console.log('  ' + bad(`${s.name} bundle MISSING: none of ${declaredSubs.length} sub-skills mirrored to ${flatSkillsDir}/`));
                    missing++;
                }
            } else {
                expectedSkillDirs.add(s.name);
                if (hasSkillMd(path.join(flatSkillsDir, s.name))) {
                    console.log('  ' + ok(`${s.name}`));
                    present++;
                } else {
                    console.log('  ' + bad(`${s.name} MISSING: ${path.join(flatSkillsDir, s.name)}/SKILL.md not found`));
                    missing++;
                }
            }
        }
        console.log('');
    }

    // ------ orphan detection (warnings only) ------
    const orphans = [];
    function scanForOrphans(dir, labelPrefix) {
        if (!fs.existsSync(dir)) return;
        let entries;
        try { entries = readdirSync(dir); } catch { return; }
        for (const entry of entries) {
            const full = path.join(dir, entry);
            let st;
            try { st = statSync(full); } catch { continue; }
            if (!st.isDirectory()) continue;
            if (expectedSkillDirs.has(entry)) continue;
            if (!hasSkillMd(full)) continue; // only flag things that actually look like skills
            orphans.push(`${labelPrefix}${entry}`);
        }
    }
    scanForOrphans(externalSkillsDir, externalSkillsPath + '/');
    if (externalSkillsDir !== flatSkillsDir) {
        scanForOrphans(flatSkillsDir, 'skills/');
    }
    if (orphans.length > 0) {
        console.log(`${BOLD}orphans${RESET} (skill dirs not tracked by manifest — may be intentional)`);
        for (const o of orphans.slice(0, 25)) {
            console.log('  ' + warn(o));
        }
        if (orphans.length > 25) {
            console.log(`  ${DIM}… and ${orphans.length - 25} more${RESET}`);
        }
        console.log('');
    }

    // ------ cross-tool parity ------
    // For each manifest skill, list which of its applies-to tools have it on disk.
    console.log(`${BOLD}cross-tool parity${RESET} (${DIM}applies-to vs on-disk at default ~/.TOOL homes${RESET})`);
    function parityCheck(entries, sectionLabel, getTargetPath) {
        for (const entry of entries) {
            if (entry['catalog-only']) continue;
            const appliesTo = entry['applies-to'];
            if (!appliesTo || !Array.isArray(appliesTo)) continue;
            const hits = [];
            const miss = [];
            for (const at of appliesTo) {
                // Resolve canonical tool name back to internal config key where applicable
                let toolKey = at;
                if (at === 'claude') toolKey = 'claude-code-4.5';
                const cfg = TOOL_CONFIG[toolKey];
                if (!cfg) continue;
                const p = getTargetPath(homeDir, cfg, entry);
                if (hasSkillMd(p)) hits.push(at);
                else miss.push(at);
            }
            if (miss.length === 0) {
                console.log('  ' + ok(`${sectionLabel} ${entry.name}: all ${hits.length} tools`));
            } else if (hits.length === 0) {
                console.log('  ' + bad(`${sectionLabel} ${entry.name}: none of ${appliesTo.length} tools (expected: ${appliesTo.join(',')})`));
            } else {
                console.log('  ' + warn(`${sectionLabel} ${entry.name}: ${hits.join(',')} ✓  |  ${miss.join(',')} ✗`));
            }
        }
    }
    // Exclude multi-subpath(s) bundles from the simple single-skill parity check;
    // their sub-skills are verified by the agent-skills section above.
    const agentSkillsForParity = (manifest['agent-skills'] || []).filter(s => !s['catalog-only'] && s.repo && !s['multi-subpath'] && !s['multi-subpaths']);
    parityCheck(agentSkillsForParity, '[agent-skill]', (home, cfg, entry) => {
        const ext = cfg.externalSkillsSubpath || 'skills';
        return path.join(home, cfg.targetSubdir, ext, entry.name);
    });
    console.log('');

    // ------ summary ------
    const total = present + missing;
    const colourForSummary = missing === 0 ? GREEN : RED;
    console.log(`${BOLD}summary:${RESET} ${colourForSummary}${present}/${total}${RESET} skills present · ${missing} missing · ${orphans.length} orphans${partial ? ` · ${partial} partial` : ''}`);

    process.exit(missing === 0 ? 0 : 1);
}

async function main() {
    const args = process.argv.slice(2);
    // Diagnostic: dump the canonical TOOL_CONFIG as JSON and exit. The test
    // suite reads this (via execSync) so it asserts against the SINGLE source
    // of truth instead of a hand-copied map that drifts.
    if (args.includes('--dump-config')) {
        process.stdout.write(JSON.stringify(TOOL_CONFIG));
        return;
    }
    // Standalone reconcile: setup-external.sh clones agent-skills into
    // ~/.codex/skills AFTER bootstrap has finished, so it calls back here to
    // link the new arrivals into the Ainb scoped home. No-op when that home
    // does not exist.
    if (args.includes('--reconcile-scoped-skills')) {
        const homeArg = args.find(arg => arg.startsWith('--homeDir='));
        const homeDir = homeArg ? homeArg.split('=')[1] : os.homedir();
        const result = reconcileAinbCodexSkills(homeDir, path.join(homeDir, TOOL_CONFIG.codex.targetSubdir, 'skills'));
        console.log(result
            ? `Ainb scoped Codex home: linked ${result.linked} skills, preserved ${result.preserved} existing entries`
            : 'No Ainb scoped Codex home to reconcile');
        return;
    }
    const toolArg = args.find(arg => arg.startsWith('--tool='));
    const targetFolderArg = args.find(arg => arg.startsWith('--targetFolder='));
    const homeDirArg = args.find(arg => arg.startsWith('--homeDir='));
    const packagesArg = args.find(arg => arg.startsWith('--packages='));
    const selectPackagesFlag = args.includes('--selectPackages');
    const verifyFlag = args.includes('--verify');
    const sddShortcut = args.includes('--sdd');
    // If --selectPackages is passed, we want interactive package selection
    const isNonInteractive = (!!toolArg || sddShortcut) && !selectPackagesFlag;

    let tool = toolArg ? toolArg.split('=')[1] : null;
    let targetFolder = targetFolderArg ? targetFolderArg.split('=')[1] : null;
    let overrideHomeDir = homeDirArg ? homeDirArg.split('=')[1] : null;

    // Parse --packages=skills/webapp-testing,agents/engineering,...
    let specifiedPackages = null;
    if (packagesArg) {
        specifiedPackages = packagesArg.split('=')[1].split(',').map(p => p.trim());
    }

    // Convenience: allow --sdd without specifying a tool
    if (!tool && sddShortcut) {
        tool = 'sdd';
    }

    if (!tool) {
        const answers = await inquirer.prompt([
            {
                type: 'list',
                name: 'tool',
                message: 'Select the tool:',
                choices: [...Object.keys(TOOL_CONFIG), 'sdd'],
            },
        ]);
        tool = answers.tool;
    }

    // Verify mode: read-only integrity check, never mutates filesystem.
    if (verifyFlag) {
        await handleVerify(tool, overrideHomeDir);
        return;
    }

    // Handle SDD-only installation mode (no rules), copying assets from spec-kit into a project
    if (tool === 'sdd') {
        // Single, simple path: clone repo then copy assets
        const repo = process.env.SPEC_KIT_REPO || 'https://github.com/github/spec-kit.git';
        const ref = process.env.SPEC_KIT_REF || '';
        // pick destination
        const dest = targetFolder || (await inquirer.prompt([{ type: 'input', name: 'sddDest', message: 'Project folder for Spec Kit (SDD) assets:', validate: (v) => !!v.trim() || 'Folder name required' }])).sddDest;
        const clonePath = await cloneSpecKit(repo, ref);
        await copySpecKitAssets(clonePath, dest);
        return;
    }

    const config = TOOL_CONFIG[tool];

    // Handle ClawdHub skills (copy to target workspace/skills/)
    if (config.useClawdhubStructure) {
        await handleClawdhubSkillsCopy(tool, config, targetFolder, isNonInteractive, specifiedPackages);
        return;
    }

    // Handle packages structure (new catalog-based structure)
    if (config.usePackagesStructure) {
        await handlePackagesStructureCopy(tool, config, overrideHomeDir, targetFolder, isNonInteractive, specifiedPackages);
        return;
    }

    if (config.copyEntireFolder) {
        await handleFullDirectoryCopy(tool, config, overrideHomeDir, targetFolder);
        return;
    }

    if (config.copySharedContent) {
        await handleSharedContentCopy(tool, config, targetFolder);
        return;
    }

    if (!targetFolder) {
        const answers = await inquirer.prompt([
            {
                type: 'input',
                name: 'targetFolder',
                message: 'Enter the target project folder:',
                validate: (input) => !!input.trim() || 'Folder name required',
            },
        ]);
        targetFolder = answers.targetFolder;
    }
    
    showProgress('Creating target directory');
    if (!fs.existsSync(targetFolder)) {
        fs.mkdirSync(targetFolder, { recursive: true });
        completeProgress(`Created folder: ${targetFolder}`);
    } else {
        completeProgress(`Using existing folder: ${targetFolder}`);
    }

    showProgress('Copying tool-specific rules');
    const destDir = path.join(targetFolder, config.targetSubdir);
    fs.mkdirSync(destDir, { recursive: true });
    
    const rulePath = path.join(__dirname, config.ruleDir, config.ruleGlob);
    fs.copyFileSync(rulePath, path.join(destDir, config.ruleGlob));
    
    for (const rule of ALWAYS_COPY_RULES) {
        fs.copyFileSync(path.join(GENERAL_RULES_DIR, rule), path.join(destDir, rule));
    }
    completeProgress('Copied core rules');

    const copiedFiles = [config.ruleGlob, ...ALWAYS_COPY_RULES];
    const generalRuleFiles = getGeneralRuleFiles();
    if (!isNonInteractive && generalRuleFiles.length > 0) {
        const { selectedGeneralRules } = await inquirer.prompt([
            {
                type: 'checkbox',
                name: 'selectedGeneralRules',
                message: 'Select additional general rules to copy:',
                choices: generalRuleFiles,
            },
        ]);
        
        if (selectedGeneralRules && selectedGeneralRules.length > 0) {
            showProgress('Copying additional rules');
            for (const ruleFile of selectedGeneralRules) {
                fs.copyFileSync(path.join(GENERAL_RULES_DIR, ruleFile), path.join(destDir, ruleFile));
                copiedFiles.push(ruleFile);
            }
            completeProgress(`Copied ${selectedGeneralRules.length} additional rules`);
        }
    }

    // Copy shared content to specific target if specified
    if (config.sharedContentTarget) {
        const targetDir = path.join(targetFolder, config.sharedContentTarget);
        showProgress(`Copying shared content to ${config.sharedContentTarget}`);
        const sharedSourceDir = path.join(__dirname, config.sharedContentDir);
        fs.mkdirSync(targetDir, { recursive: true });
        const excludeFiles = getEffectiveExcludeFiles(tool, config);
        const sharedFilesCopied = copyDirectoryRecursive(sharedSourceDir, targetDir, excludeFiles, config.templateSubstitutions || {});
        completeProgress(`Copied ${sharedFilesCopied} shared files to ${config.sharedContentTarget}`);
    }

    // Copy MCP file to specified target if specified
    if (config.mcpFile && config.mcpTarget) {
        showProgress('Copying MCP configuration');
        const sourcePath = path.join(__dirname, config.mcpFile);
        const destPath = path.join(targetFolder, config.mcpTarget);
        
        if (fs.existsSync(sourcePath)) {
            fs.mkdirSync(path.dirname(destPath), { recursive: true });
            fs.copyFileSync(sourcePath, destPath);
            completeProgress(`Copied MCP config to ${config.mcpTarget}`);
        }
    }

    // Perform special file copies
    if (config.specialCopies) {
        showProgress('Performing special file copies');
        let specialFilesCopied = 0;
        for (const copy of config.specialCopies) {
            const sourcePath = path.join(__dirname, copy.source);
            const destPath = path.join(targetFolder, copy.dest);
            const fileName = path.basename(copy.source);

            if (fs.existsSync(sourcePath)) {
                fs.mkdirSync(path.dirname(destPath), { recursive: true });

                if (config.templateSubstitutions && config.templateSubstitutions[fileName]) {
                    let content = fs.readFileSync(sourcePath, 'utf8');
                    content = substituteTemplate(content, config.templateSubstitutions[fileName]);
                    fs.writeFileSync(destPath, content);
                } else {
                    fs.copyFileSync(sourcePath, destPath);
                }
                specialFilesCopied++;
            }
        }
        completeProgress(`Copied ${specialFilesCopied} special files`);
    }

    

    showProgress('Generating rule registry');
    const registry = {};
    for (const file of copiedFiles) {
        const filePath = path.join(destDir, file);
        const front = parseFrontMatter(filePath);
        if (front) {
            registry[file.replace(/\..*$/, '')] = {
                path: path.join(config.targetSubdir, file),
                globs: Array.isArray(front.globs) ? front.globs : (front.globs ? [front.globs] : []),
                alwaysApply: !!front.alwaysApply
            };
        }
    }
    fs.writeFileSync(path.join(destDir, 'rule-registry.json'), JSON.stringify(registry, null, 4));
    completeProgress('Generated rule registry');

    console.log('\n\x1b[32m🎉 Setup complete!\x1b[0m');
    console.log(`Files copied to: ${destDir}`);
}

// Only run the installer when executed directly (`node bootstrap.js …`),
// NOT when imported (e.g. the jest suite imports TOOL_CONFIG below).
if (process.argv[1] && path.resolve(process.argv[1]) === __filename) {
    main().catch((err) => {
        console.error(err);
        process.exit(1);
    });
}

// Exported for tests so the suite asserts against the SINGLE source of truth
// instead of a hand-copied TOOL_CONFIG that silently drifts.
export { TOOL_CONFIG };

// --- Spec Kit integration: clone-on-demand, then copy ---
import { execSync } from 'child_process';

async function cloneSpecKit(repoUrl, ref = '') {
    const base = fs.mkdtempSync(path.join(os.tmpdir(), 'spec-kit-'));
    const cloneDir = path.join(base, 'src');
    showProgress(`Cloning Spec Kit from ${repoUrl}`);
    execSync(`git clone --depth 1 ${repoUrl} ${cloneDir}`, { stdio: 'pipe' });
    if (ref && ref.trim()) {
        execSync(`git -C ${cloneDir} fetch origin ${ref} --depth 1`, { stdio: 'pipe' });
        execSync(`git -C ${cloneDir} checkout ${ref}`, { stdio: 'pipe' });
    }
    completeProgress('Cloned Spec Kit');
    return cloneDir;
}
async function copySpecKitAssets(specKitRoot, projectRoot) {
    const requiredFiles = {
        claudeCommands: [
            { source: '.claude/commands/specify.md', dest: '.claude/commands/sdd-specify.md' },
            { source: '.claude/commands/plan.md', dest: '.claude/commands/sdd-plan.md' },
            { source: '.claude/commands/tasks.md', dest: '.claude/commands/sdd-tasks.md' },
        ],
        scripts: [
            'scripts/create-new-feature.sh',
            'scripts/setup-plan.sh',
            'scripts/check-task-prerequisites.sh',
            'scripts/common.sh',
            'scripts/get-feature-paths.sh',
            'scripts/update-agent-context.sh',
        ],
        templates: [
            'templates/spec-template.md',
            'templates/plan-template.md',
            'templates/tasks-template.md',
            'templates/agent-file-template.md',
        ],
        memory: [
            'memory/constitution.md',
        ],
    };

    const exists = (p) => fs.existsSync(p);
    const src = (rel) => path.join(specKitRoot, rel);
    const dst = (rel) => path.join(projectRoot, rel);

    if (!exists(specKitRoot)) {
        throw new Error(`[SDD] Spec Kit path not found: ${specKitRoot}`);
    }

    console.log(`\n⠋ Installing Spec Kit (SDD) assets from: ${specKitRoot}`);

    // Ensure directories
    const ensureParent = (p) => fs.mkdirSync(path.dirname(p), { recursive: true });
    const copyFileIdempotent = (from, to, makeExecutable = false) => {
        ensureParent(to);
        if (exists(to)) {
            const a = fs.readFileSync(from);
            const b = fs.readFileSync(to);
            if (Buffer.compare(a, b) === 0) {
                return 'skipped';
            }
            fs.copyFileSync(to, `${to}.bak`);
        }
        fs.copyFileSync(from, to);
        if (makeExecutable) {
            try { fs.chmodSync(to, 0o755); } catch {}
        }
        return 'copied';
    };

    // Commands (with renaming)
    for (const cmd of requiredFiles.claudeCommands) {
        const sourcePath = cmd.source;
        const destPath = cmd.dest;
        const from = src(`.${path.sep}${sourcePath.split('/').slice(1).join(path.sep)}`); // map .claude/commands under spec-kit root
        const to = dst(destPath);
        if (!exists(from)) {
            // In spec-kit, commands live at .claude/commands
            const alt = src(sourcePath);
            copyFileIdempotent(exists(alt) ? alt : from, to);
        } else {
            copyFileIdempotent(from, to);
        }
    }

    // Scripts (executable)
    for (const rel of requiredFiles.scripts) {
        const from = src(rel);
        const to = dst(rel);
        copyFileIdempotent(from, to, true);
    }

    // Templates
    for (const rel of requiredFiles.templates) {
        const from = src(rel);
        const to = dst(rel);
        copyFileIdempotent(from, to);
    }

    // Memory
    for (const rel of requiredFiles.memory) {
        const from = src(rel);
        const to = dst(rel);
        copyFileIdempotent(from, to);
    }

    // Optional quickstart doc (generated)
    const quickstartPath = dst('docs/sdd-quickstart.md');
    ensureParent(quickstartPath);
    if (!exists(quickstartPath)) {
        const qs = `# Spec-Driven Development (SDD) Quickstart\n\n- Requires: Git, bash (macOS/Linux/WSL).\n- Commands live in \`.claude/commands\` for Claude Code.\n\nWorkflow:\n- /sdd-specify → creates branch + \`specs/###-.../spec.md\`\n- /sdd-plan → fills \`plan.md\` and generates research/data model/contracts/quickstart\n- /sdd-tasks → creates \`tasks.md\` from available docs\n\nRun manually (if needed):\n- \`bash scripts/create-new-feature.sh --json \"My feature\"\`\n- \`bash scripts/setup-plan.sh --json\` (must be on feature branch)\n- \`bash scripts/check-task-prerequisites.sh --json\`\n\nBranch rule: must match \`^[0-9]{3}-\` for /sdd-plan and /sdd-tasks.\n`;
        fs.writeFileSync(quickstartPath, qs);
    }

    console.log('\x1b[32m✓ Installed Spec Kit assets\x1b[0m');
}
