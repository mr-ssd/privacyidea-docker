import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const toolchain = new URL('../tools/openspec/', import.meta.url)
const releasePath = '.github/workflows/release.yml'
const feederPath = '.github/workflows/check-pi-version.yml'
const expression = value => '${{ ' + value + ' }}'
const validated = name => expression('needs.validate.outputs.' + name)

function equal(actual, expected, label) {
  // Identify the binding without logging a potentially misconfigured value.
  assert.ok(actual === expected, label)
}

function onlyStep(job, predicate, label) {
  assert.ok(Array.isArray(job?.steps), label + ': missing job steps')
  const matches = job.steps.filter(predicate)
  equal(matches.length, 1, label + ': expected exactly one matching step')
  return matches[0]
}

function directNeeds(job) {
  const needs = job?.needs
  return Array.isArray(needs) ? needs : [needs]
}

function readWorkflow(yaml, path) {
  const source = readFileSync(new URL('../' + path, import.meta.url), 'utf8')
  const doc = yaml.parseDocument(source, { strict: true, uniqueKeys: true, stringKeys: true })
  assert.ok(doc.errors.length === 0 && doc.warnings.length === 0, path + ': invalid or ambiguous YAML')
  equal(doc.directives.yaml.version, '1.2', path + ': expected YAML 1.2')
  return doc.toJS({ maxAliasCount: 0 })
}

function checkRelease(workflow) {
  const inputs = workflow?.on?.workflow_dispatch?.inputs
  equal(inputs?.channel?.type, 'choice', 'dispatch channel type')
  equal(inputs.channel.default, 'release', 'dispatch channel default')
  const options = inputs.channel.options
  assert.ok(Array.isArray(options) && options.length === 2 &&
    options.includes('release') && options.includes('edge'), 'dispatch channel options')
  equal(inputs.pi_version?.type, 'string', 'dispatch pi_version type')
  equal(inputs.pi_version.required, false, 'dispatch pi_version optional')
  equal(inputs.pi_version.default, undefined, 'dispatch pi_version has no default')

  const jobs = workflow.jobs
  for (const [consumer, producers] of Object.entries({
    reserve: ['validate'],
    build: ['validate', 'reserve'],
    test: ['validate', 'build'],
    publish: ['validate', 'reserve', 'build', 'test'],
    'publish-edge': ['validate', 'build', 'test'],
  })) {
    for (const producer of producers) {
      assert.ok(directNeeds(jobs?.[consumer]).includes(producer),
        consumer + '.needs: missing direct dependency ' + producer)
    }
  }
  const validate = onlyStep(jobs?.validate, step => step?.id === 'validate', 'validate')
  equal(validate.run, '.github/scripts/resolve-release-input.sh', 'validate resolver invocation')
  for (const [name, value] of Object.entries({
    EVENT_NAME: 'github.event_name',
    EVENT_REF: 'github.ref',
    EVENT_REF_TYPE: 'github.ref_type',
    EVENT_REF_NAME: 'github.ref_name',
    INPUT_CHANNEL: 'github.event.inputs.channel',
    INPUT_VERSION: 'github.event.inputs.pi_version',
    PI_MIN_SUPPORTED_VERSION: 'env.PI_MIN_SUPPORTED_VERSION',
    REBUILD_INTENT_MAX_AGE_DAYS: 'env.REBUILD_INTENT_MAX_AGE_DAYS',
  })) {
    equal(validate.env?.[name], expression(value), 'validate.env.' + name)
  }
  for (const name of ['route', 'version', 'identity', 'requirements_ref', 'channel', 'staging_tag', 'sha_short']) {
    equal(jobs.validate.outputs?.[name], expression('steps.validate.outputs.' + name), 'validate.outputs.' + name)
  }

  for (const [jobName, id] of [['reserve', 'reserve'], ['publish', 'promote']]) {
    const step = onlyStep(jobs[jobName], step => step?.id === id, id)
    equal(step.run, 'bash .github/scripts/promote-release.sh ' + id, id + ' invocation')
    const shared = {
      ROUTE: validated('route'),
      VERSION: validated('version'),
      IDENTITY: id === 'reserve' ? validated('identity') : expression('needs.reserve.outputs.identity'),
      REF_NAME: expression('github.ref_name'),
      REQUIREMENTS_REF: validated('requirements_ref'),
      GHCR_REPO: expression('steps.targets.outputs.ghcr_repo'),
      COMMIT_SHA: expression('github.sha'),
      RUN_URL: expression('github.server_url') + '/' + expression('github.repository') +
        '/actions/runs/' + expression('github.run_id') + '/attempts/' + expression('github.run_attempt'),
      INTENTS_REMOTE_URL: 'https://x-access-token:' + expression('secrets.GITHUB_TOKEN') +
        '@github.com/' + expression('github.repository') + '.git',
      INTENT_STORE_DIR: expression('runner.temp') + '/release-intents',
      REBUILD_INTENT_MAX_AGE_DAYS: expression('env.REBUILD_INTENT_MAX_AGE_DAYS'),
    }
    const promotion = {
      HUB_ENABLED: 'true',
      HUB_REPO: expression('steps.targets.outputs.hub_repo'),
      GH_TOKEN: expression('secrets.GITHUB_TOKEN'),
      TESTED_DIGEST: expression('steps.tested.outputs.digest'),
      HUB_DIGEST: expression('needs.build.outputs.hub_digest || steps.tested.outputs.digest'),
      SHA_SHORT: validated('sha_short'),
      JOURNAL: expression('runner.temp') + '/promotion-journal.md',
    }
    const bindings = id === 'reserve' ? shared : { ...shared, ...promotion }
    for (const [name, value] of Object.entries(bindings)) {
      equal(step.env?.[name], value, id + '.env.' + name)
    }
  }
  equal(jobs.reserve.outputs?.identity, expression('steps.reserve.outputs.identity'), 'reserve.outputs.identity')

  const build = onlyStep(jobs.build,
    step => step?.uses?.startsWith('docker/build-push-action@'), 'staging build')
  const args = build.with?.['build-args']?.trim().split(/\s*\n\s*/) ?? []
  for (const [key, value] of [['PI_VERSION', 'version'], ['PI_REQUIREMENTS_REF', 'requirements_ref']]) {
    const bindings = args.filter(arg => arg.startsWith(key + '='))
    equal(bindings.length, 1, 'staging build: expected one ' + key)
    equal(bindings[0], key + '=' + validated(value), 'staging build: ' + key)
  }

  const release = onlyStep(jobs.publish,
    step => step?.uses?.startsWith('softprops/action-gh-release@'), 'GitHub release')
  const condition = release.if?.trim().replace(/^\$\{\{\s*|\s*\}\}$/g, '')
  equal(condition, "needs.validate.outputs.route == 'numeric'", 'GitHub release must be numeric-only')
}

const feederSource = '. .github/scripts/release-refs.sh'
const feederFilters = {
  versions: 'is_numeric_tag "$tag" && printf \'%s\\n\' "$tag"',
  reconcile: 'is_numeric_tag "$tag" || continue',
}

function checkFeeder(workflow) {
  for (const [id, filter] of Object.entries(feederFilters)) {
    const step = onlyStep(workflow?.jobs?.['sync-tags'], step => step?.id === id, id)
    const lines = step.run?.split('\n').map(line => line.trim()) ?? []
    const source = lines.indexOf(feederSource)
    assert.ok(source >= 0, id + ': missing release-refs source')
    assert.ok(lines.indexOf(filter) > source, id + ': missing numeric-tag filter after sourcing helper')
  }
}

function checkContainerSourceLabel() {
  const dockerfile = readFileSync(new URL('../Dockerfile', import.meta.url), 'utf8')
  assert.ok(dockerfile.split('\n').some(line =>
    line.trim() === 'org.opencontainers.image.source="https://github.com/mr-ssd/privacyidea-docker"'),
  'Dockerfile: missing canonical OCI source label for GHCR package association')
}

function checkMutations(yaml, baseline, feederBaseline) {
  const fixture = mkdtempSync(join(tmpdir(), 'release-wiring-'))
  try {
    mkdirSync(join(fixture, 'tests'))
    mkdirSync(join(fixture, '.github/workflows'), { recursive: true })
    mkdirSync(join(fixture, 'tools/openspec'), { recursive: true })
    const script = join(fixture, 'tests/check-release-workflow-wiring.mjs')
    copyFileSync(new URL(import.meta.url), script)
    copyFileSync(new URL('../Dockerfile', import.meta.url), join(fixture, 'Dockerfile'))
    const feeder = join(fixture, feederPath)
    writeFileSync(feeder, yaml.stringify(feederBaseline))
    const release = join(fixture, releasePath)

    function run(label, expectedError) {
      const result = spawnSync(process.execPath, [script, '--check-only'], { encoding: 'utf8' })
      if (result.error) throw result.error
      if (expectedError) {
        assert.ok(result.status === 1 && result.stderr.includes(expectedError),
          label + ': expected refusal for ' + expectedError)
      } else {
        equal(result.status, 0, label + ': valid fixture failed: ' + result.stderr)
      }
    }

    writeFileSync(release, yaml.stringify(baseline))
    run('missing parser', 'locked YAML parser unavailable')
    symlinkSync(new URL('node_modules', toolchain), join(fixture, 'tools/openspec/node_modules'), 'dir')
    run('valid reformatted YAML')
    rmSync(release)
    run('unreadable workflow', 'ENOENT')
    writeFileSync(release, 'jobs: [\n')
    run('invalid YAML', 'invalid or ambiguous YAML')
    writeFileSync(release, 'jobs: {}\njobs: {}\n')
    run('duplicate YAML key', 'invalid or ambiguous YAML')

    for (const [jobName, stepId, binding] of [
      ['validate', 'validate', 'INPUT_CHANNEL'],
      ['reserve', 'reserve', 'INTENT_STORE_DIR'],
      ['publish', 'promote', 'TESTED_DIGEST'],
    ]) {
      const changed = structuredClone(baseline)
      const job = changed.jobs[jobName]
      const step = job.steps.find(step => step.id === stepId)
      job.env = { ...job.env, [binding]: step.env[binding] }
      delete step.env[binding]
      writeFileSync(release, yaml.stringify(changed))
      run('moved ' + stepId + ' binding', stepId + '.env.' + binding)
    }

    for (const [consumer, producer] of [
      ['reserve', 'validate'],
      ['build', 'validate'],
      ['build', 'reserve'],
      ['test', 'validate'],
      ['test', 'build'],
      ['publish', 'validate'],
      ['publish', 'reserve'],
      ['publish', 'build'],
      ['publish', 'test'],
      ['publish-edge', 'validate'],
      ['publish-edge', 'build'],
      ['publish-edge', 'test'],
    ]) {
      const changed = structuredClone(baseline)
      const job = changed.jobs[consumer]
      job.needs = directNeeds(job).filter(dependency => dependency !== producer)
      writeFileSync(release, yaml.stringify(changed))
      run('removed ' + consumer + ' dependency', consumer + '.needs: missing direct dependency ' + producer)
    }

    const changed = structuredClone(baseline)
    const releaseStep = changed.jobs.publish.steps.find(step => step.uses?.startsWith('softprops/action-gh-release@'))
    delete releaseStep.if
    writeFileSync(release, yaml.stringify(changed))
    run('removed numeric-only condition', 'GitHub release must be numeric-only')

    writeFileSync(release, yaml.stringify(baseline))
    for (const id of ['versions', 'reconcile']) {
      for (const [line, diagnostic] of [
        [feederSource, 'missing release-refs source'],
        [feederFilters[id], 'missing numeric-tag filter'],
      ]) {
        const fixtureWorkflow = structuredClone(feederBaseline)
        const step = fixtureWorkflow.jobs['sync-tags'].steps.find(step => step.id === id)
        step.run = step.run.split('\n').filter(shellLine => shellLine.trim() !== line).join('\n')
        writeFileSync(feeder, yaml.stringify(fixtureWorkflow))
        run('removed feeder line from ' + id, id + ': ' + diagnostic)
      }
    }
  } finally {
    rmSync(fixture, { recursive: true, force: true })
  }
}

try {
  const require = createRequire(new URL('package.json', toolchain))
  let yaml
  try {
    yaml = require('./node_modules/yaml')
  } catch {
    throw new Error('locked YAML parser unavailable. Run npm ci --engine-strict --prefix tools/openspec')
  }
  const release = readWorkflow(yaml, releasePath)
  checkRelease(release)
  const feeder = readWorkflow(yaml, feederPath)
  checkFeeder(feeder)
  checkContainerSourceLabel()
  if (process.argv[2] !== '--check-only') checkMutations(yaml, release, feeder)
  console.log('Release workflow wiring passed' + (process.argv[2] === '--check-only' ? '' : ', including refusal fixtures'))
} catch (error) {
  console.error('Release workflow wiring failed: ' + error.message)
  process.exitCode = 1
}
