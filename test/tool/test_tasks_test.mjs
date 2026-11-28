import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import {
	TEST_SUITE_NAMES,
	formatTestTaskHelp,
	parseTestTaskArguments,
	resolveTestTask,
	runTestTask,
} from "../../tool/test_tasks.mjs";

test("root manifest exposes only grouped task entry points", () => {
	const packageJson = JSON.parse(readFileSync("package.json", "utf8"));
	assert.deepEqual(Object.keys(packageJson.scripts).sort(), [
		"build",
		"check",
		"deploy",
		"dev",
		"firebase",
		"functions",
		"release",
		"test",
	]);
	assert.equal(packageJson.scripts.build, "node tool/build_tasks.mjs");
	assert.equal(packageJson.scripts.check, "node tool/check_tasks.mjs");
	assert.equal(packageJson.scripts.deploy, "node tool/deploy_tasks.mjs");
	assert.equal(packageJson.scripts.dev, "node tool/dev_tasks.mjs");
	assert.equal(packageJson.scripts.firebase, "node tool/firebase_tasks.mjs");
	assert.equal(packageJson.scripts.functions, "node tool/functions_tasks.mjs");
	assert.equal(packageJson.scripts.release, "node tool/release_tasks.mjs");
	assert.equal(packageJson.scripts.test, "node tool/test_tasks.mjs");
	assert.deepEqual(
		Object.keys(packageJson.scripts).filter((name) => name.includes(":")),
		[],
	);
	for (const legacyName of [
		"analyze:firebase-environment",
		"audit:functions",
		"audit:runtime",
		"build:functions",
		"ci:functions",
		"deploy:backend",
		"firebase-emulators",
		"firebase:emulator-runtime-check",
		"firebase:indexes",
		"firebase:login",
		"firebase:runtime-check",
		"install:functions",
		"release:gate",
		"verify:firebase-apple-macos",
	]) {
		assert.equal(packageJson.scripts[legacyName], undefined);
	}
});

test("lists every supported suite and treats an omitted suite as help", () => {
	assert.deepEqual(parseTestTaskArguments([]), { help: true });
	assert.deepEqual(parseTestTaskArguments(["--help"]), { help: true });
	assert.deepEqual(TEST_SUITE_NAMES, [
		"auth-startup",
		"client-sync",
		"database-migrations",
		"device-pairing",
		"external-links",
		"firebase-apple",
		"firebase-emulator-android",
		"firebase-emulator-auth-recovery",
		"firebase-emulator-config",
		"firebase-emulator-deletion",
		"firebase-emulator-functions",
		"firebase-emulator-pairing",
		"firebase-emulator-review",
		"firebase-environment-android",
		"firebase-environment-web",
		"firebase-rules",
		"firebase-runtime",
		"functions",
		"hosting",
		"image-share",
		"ios-build-policy",
		"keep-import",
		"lighthouse",
		"localization",
		"macos-build-policy",
		"mobile-web",
		"oauth-recovery",
		"offline-browser",
		"release",
		"release-core",
		"reminders",
		"review-prompts",
		"search",
		"storage-clear-e2e",
		"subscription-management",
		"unit",
		"visibility",
		"web-logout",
		"web-release",
		"web-sign-out-lock",
		"windows-build-policy",
	]);
	assert.match(formatTestTaskHelp(), /npm test <suite>/);
});

test("declared task commands reference existing repository files", () => {
	const root = new URL("../../", import.meta.url);
	const sourceFile =
		/^(?:\.\/)?(?:scripts|test|tool)\/[\w/.-]+\.(?:dart|mjs|mts|ts|py|sh)$/;
	for (const suite of TEST_SUITE_NAMES) {
		for (const operation of resolveTestTask([suite]).operations) {
			for (const argument of [operation.command, ...(operation.args ?? [])]) {
				if (!sourceFile.test(argument ?? "")) continue;
				assert.ok(
					existsSync(new URL(argument, root)),
					`${suite} references missing ${argument}`,
				);
			}
		}
	}
});

test("search suite validates site types and built visibility", () => {
	assert.deepEqual(resolveTestTask(["search"]).operations, [
		{
			args: [
				"--experimental-strip-types",
				"--test",
				"test/site_account_manage_test.mts",
				"test/site_assets_test.mts",
				"test/site_public_documents_test.mts",
				"test/site_public_stats_test.mts",
				"test/site_share_viewer_test.mts",
				"test/site_store_platform_test.mts",
			],
			command: "node",
			environment: {},
			type: "process",
		},
		{
			args: ["--prefix", "site", "test"],
			command: "npm",
			environment: {},
			type: "process",
		},
		{
			args: ["--prefix", "site", "run", "check"],
			command: "npm",
			environment: {},
			type: "process",
		},
		{
			args: ["--prefix", "admin-site", "test"],
			command: "npm",
			environment: {},
			type: "process",
		},
		{
			args: ["--prefix", "admin-site", "run", "check"],
			command: "npm",
			environment: {},
			type: "process",
		},
		{
			args: ["scripts/validate_visibility.mjs", "build/web"],
			command: "node",
			environment: {},
			type: "process",
		},
		{
			args: ["scripts/validate_admin_bundle.mjs", "build/admin"],
			command: "node",
			environment: {},
			type: "process",
		},
	]);
});

test("resolves individual process and pinned-runtime suites", () => {
	assert.deepEqual(resolveTestTask(["firebase-runtime"]).operations, [
		{
			args: [
				"--test",
				"test/tool/admin_workspace_policy_test.mjs",
				"test/tool/firebase_runtime_policy_test.mjs",
			],
			command: "node",
			environment: {},
			type: "process",
		},
	]);
	assert.deepEqual(resolveTestTask(["functions"]).operations, [
		{
			args: ["--", "npm", "--prefix", "functions", "test"],
			type: "functions",
		},
	]);
});

test("focused PR suites pin every required Flutter test path", () => {
	const expectedTests = {
		"database-migrations": ["test/database_merge_migration_test.dart"],
		"keep-import": [
			"test/google_keep_import_service_test.dart",
			"test/google_keep_import_discoverability_test.dart",
		],
		"review-prompts": ["test/review_prompt_service_test.dart"],
		"subscription-management": ["test/subscription_management_test.dart"],
	};

	for (const [suite, paths] of Object.entries(expectedTests)) {
		assert.deepEqual(resolveTestTask([suite]).operations, [
			{
				args: ["test", ...paths],
				command: "flutter",
				environment: {},
				type: "process",
			},
		]);
	}
});

test("release gate registers every Flutter test, including browser-only files", () => {
	const operations = resolveTestTask(["release-core"]).operations;
	const args = operations.flatMap((operation) => operation.args ?? []).join(" ");
	for (const relative of readdirSync("test", { recursive: true })) {
		if (!relative.endsWith("_test.dart")) continue;
		const file = `test/${relative.split(path.sep).join("/")}`;
		assert.ok(args.includes(file), `${file} must run in release-core`);
	}
});

test("fallback unit suite avoids focused suites and routes browser tests to Chrome", () => {
	const fallback = resolveTestTask(["unit"]).operations;
	const focused = TEST_SUITE_NAMES.filter(
		(name) => !["unit", "release", "release-core"].includes(name),
	)
		.flatMap((name) => resolveTestTask([name]).operations)
		.flatMap((operation) => operation.args ?? [])
		.join(" ");
	for (const operation of fallback) {
		for (const file of operation.args.filter((arg) => arg.endsWith("_test.dart"))) {
			assert.ok(!focused.includes(file), `${file} already has a focused suite`);
			if (file === "test/storage_authorization_popup_test.dart") {
				assert.ok(operation.args.includes("--dart-define=DROPBOX_CLIENT_ID=synthetic-client"));
			}
			assert.equal(
				operation.args.includes("chrome"),
				/@TestOn\(['"]browser['"]\)/.test(readFileSync(file, "utf8")),
				file,
			);
		}
	}
});

test("web release builds the combined site before deterministic validation", () => {
	const all = resolveTestTask(["web-release"]).operations;
	const offline = resolveTestTask(["offline-browser"]).operations;
	assert.deepEqual(all.slice(-offline.length), offline);
	const operations = all.slice(0, -offline.length);
	assert.deepEqual(operations[0], {
		args: [],
		command: "./scripts/build_web.sh",
		environment: {},
		type: "process",
	});
	assert.deepEqual(operations.at(-3), {
		args: ["--prefix", "site", "run", "test:mobile"],
		command: "npm",
		environment: {},
		type: "process",
	});
	assert.equal(operations.at(-2).type, "firebase");
	assert.deepEqual(operations.at(-2).args, [
		"--",
		"emulators:exec",
		"--only",
		"hosting",
		"--config",
		"firebase.emulators.json",
		"--project",
		"better-keep-notes",
		"./scripts/test_hosting_routes.sh",
	]);
	assert.deepEqual(operations.at(-1).args, [
		"--test",
		"test/web/beta_launcher_test.mjs",
		"test/web/firebase_emulator_auth_restart_test.mjs",
		"test/web/checkout_loading_test.mjs",
	]);
});

test("hosting assertions avoid optional local-only search tools", () => {
	const script = readFileSync("scripts/test_hosting_routes.sh", "utf8");
	assert.doesNotMatch(script, /\brg\b/);
	assert.match(script, /grep -Eiq/);
});

test("release expands suites in the established order and excludes devices", () => {
	const release = resolveTestTask(["release"]);
	const core = resolveTestTask(["release-core"]).operations;
	const offline = resolveTestTask(["offline-browser"]).operations;
	assert.deepEqual(release.operations, [...core, ...offline]);
	assert.ok(!core.some((op) => op.args.includes("node test/emulator/offline_browser.mjs")));
	const serializedOperations = JSON.stringify(release.operations);
	const orderedMarkers = [
		"build_tasks_test.mjs",
		"billing_reconciliation_runner_test.mjs",
		"check_tasks_test.mjs",
		"dependency_override_policy_test.mjs",
		"environment_example_policy_test.mjs",
		"deploy_tasks_test.mjs",
		"dev_tasks_test.mjs",
		"firebase_tasks_test.mjs",
		"functions_tasks_test.mjs",
		"git_hooks_policy_test.mjs",
		"process_runner_test.mjs",
		"release_tasks_test.mjs",
		"test_tasks_test.mjs",
		"admin_workspace_policy_test.mjs",
		"firebase_runtime_policy_test.mjs",
		"flutterfire_apple_spm_test.mjs",
		"ios_build_policy_test.mjs",
		"macos_build_policy_test.mjs",
		"macos_archive_config_test.mjs",
		"windows_build_policy_test.mjs",
		"database_merge_migration_test.dart",
		"shared_image_note_service_test.dart",
		"ios_image_share_inbox_test.dart",
		"intent_handler_pending_test.dart",
		"image_share_native_test.mjs",
		"image_share_signing_test.mjs",
		"build_web.sh",
		"site_assets_test.mts",
		"TEST_STORAGE_BACKEND=OPFS",
		"TEST_STORAGE_BACKEND=IndexedDB",
		"test_hosting_routes.sh",
		"google_keep_import_service_test.dart",
		"google_keep_import_discoverability_test.dart",
		"review_prompt_service_test.dart",
		"subscription_management_test.dart",
		"localization_policy_test.mjs",
		'"functions","test"',
		"oauth_transaction_test.dart",
		"apple_auth_test.dart",
		"async_keyed_serializer_test.dart",
		"firebase_backend_boundary_test.dart",
		"run_flutter_web_integration.mjs",
		"test_firebase_rules.sh",
		"test:emulator",
		"test:deletion",
		"review_isolation_acceptance_test.mjs",
	];
	let previousIndex = -1;
	for (const marker of orderedMarkers) {
		const index = serializedOperations.indexOf(marker, previousIndex + 1);
		assert.ok(index > previousIndex, `${marker} must retain release order`);
		previousIndex = index;
	}
	assert.doesNotMatch(serializedOperations, /physical Android|hot restart/);
});

test("forwards arguments only to physical Android suites", () => {
	const android = resolveTestTask([
		"firebase-emulator-android",
		"-d",
		"pixel-9",
	]);
	assert.deepEqual(android.operations[0].args.slice(-2), ["-d", "pixel-9"]);
	assert.throws(
		() => resolveTestTask(["firebase-runtime", "unexpected"]),
		/does not accept extra arguments/,
	);
});

test("injects emulator-only environment values into Firebase operations", () => {
	const functionsSuite = resolveTestTask(["firebase-emulator-functions"]);
	assert.equal(functionsSuite.operations.at(-1).type, "firebase");
	assert.deepEqual(functionsSuite.operations.at(-1).environment, {
		OAUTH_LEGACY_V1_ENABLED: "true",
		OAUTH_STATE_SECRET: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
	});
	const reviewSuite = resolveTestTask(["firebase-emulator-review"]);
	assert.equal(
		reviewSuite.operations.at(-1).environment
			.BETTER_KEEP_FUNCTIONS_EMULATOR_HOST,
		"127.0.0.1:15001",
	);
});

test("unknown suites fail with help and plain npm test succeeds", async () => {
	let stdout = "";
	assert.equal(
		await runTestTask([], { stdout: { write: (value) => (stdout += value) } }),
		0,
	);
	assert.match(stdout, /firebase-emulator-functions/);

	let stderr = "";
	assert.equal(
		await runTestTask(["missing"], {
			stderr: { write: (value) => (stderr += value) },
		}),
		2,
	);
	assert.match(stderr, /Unknown test suite: missing/);
	assert.match(stderr, /Usage: npm test/);
});

test("executes sequential operations and stops on the first failure", async () => {
	const calls = [];
	const exitCode = await runTestTask(["firebase-apple"], {
		processEnv: { BASE: "present" },
		runProcess: async (operation) => {
			calls.push(operation);
			return 7;
		},
	});
	assert.equal(exitCode, 7);
	assert.equal(calls.length, 1);
	assert.equal(calls[0].command, "flutter");
	assert.equal(calls[0].env.BASE, "present");
});

test("passes merged environments to Firebase without changing the parent", async () => {
	const originalLegacyValue = process.env.OAUTH_LEGACY_V1_ENABLED;
	const firebaseCalls = [];
	const exitCode = await runTestTask(["firebase-emulator-functions"], {
		processEnv: { BASE: "present" },
		runFirebase: async (args, options) => {
			firebaseCalls.push({ args, options });
			return 0;
		},
		runFunctions: async () => 0,
	});
	assert.equal(exitCode, 0);
	assert.equal(firebaseCalls.length, 2);
	assert.equal(firebaseCalls[1].options.processEnv.BASE, "present");
	assert.equal(
		firebaseCalls[1].options.processEnv.OAUTH_LEGACY_V1_ENABLED,
		"true",
	);
	assert.equal(process.env.OAUTH_LEGACY_V1_ENABLED, originalLegacyValue);
});

test("release gates pairing and both compiled web storage modes", () => {
	const operations = resolveTestTask(["release"]).operations;
	assert.ok(operations.some((op) =>
		op.args?.includes("test/e2ee_browser_storage_test.dart") &&
		op.args.includes("chrome") && op.environment.CHROME_EXECUTABLE,
	));
	assert.ok(operations.some((op) =>
		op.type === "firebase" &&
		op.args?.at(-1) === "node test/emulator/offline_browser.mjs" &&
		op.args.includes("demo-better-keep-pairing"),
	));
	const pairing = operations.find((op) =>
		op.args?.includes("test/device_pairing_code_test.dart"),
	);
	assert.ok(pairing.args.includes("test/device_approval_service_test.dart"));
	assert.ok(pairing.args.includes("test/device_verification_widget_test.dart"));
	const emulator = operations.find((op) =>
		op.args?.includes("demo-better-keep-pairing"),
	);
	assert.equal(emulator.type, "firebase");
	assert.ok(emulator.args.includes("firebase.emulator-tests.json"));
	assert.ok(emulator.args.at(-1).includes("test/emulator/device_pairing.dart"));
	assert.ok(emulator.environment.CHROME_EXECUTABLE);
	for (const mode of ["true", "false"]) {
		assert.ok(
			operations.some(
				(op) =>
					op.args?.includes(`--dart-define=WEB_BETA=${mode}`) &&
					op.args.includes("test/web_release_test.dart"),
			),
		);
	}
});

test("release core includes startup feedback regression coverage", () => {
	for (const suite of ["client-sync", "release-core"]) {
		const args = resolveTestTask([suite]).operations.flatMap(step => step.args ?? []);
		for (const file of [
			"test/sync_startup_feedback_test.dart",
			"test/manual_sync_feedback_test.dart",
			"test/sync_replica_engine_test.dart",
		]) {
			assert.ok(args.includes(file), `${suite} must run ${file}`);
		}
	}
});

test("release-core includes authenticated startup regression coverage", () => {
	const operations = JSON.stringify(resolveTestTask(["release-core"]).operations);
	for (const file of [
		"auth_startup_screen_test", "post_sign_in_coordinator_test",
		"post_sign_in_recovery_view_test", "sync_logout_check_test",
		"authenticated_startup_routing_test", "cloud_session_recovery_test",
		"offline_startup_integration_test", "user_avatar_test",
	]) assert.ok(operations.includes(`test/${file}.dart`), file);
});
