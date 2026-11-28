// Connected browser cleanup test. Run inside the isolated Firestore emulator:
// node tool/firebase_cli.mjs -- emulators:exec --only firestore \
//   --project demo-storage-clear --config firebase.emulator-tests.json \
//   "node tool/storage_clear_e2e.cjs"
// Production callable handlers and Firestore transactions are real. Email,
// account identity and provider HTTP are synthetic; no live credentials are used.
const assert = require("node:assert/strict");
const { createServer } = require("node:http");
const { spawn } = require("node:child_process");
const { randomUUID } = require("node:crypto");
const { mock } = require("node:test");
assert.match(
	process.env.FIRESTORE_EMULATOR_HOST || "",
	/^(127\.0\.0\.1|localhost):\d+$/,
);
assert.equal(process.env.GCLOUD_PROJECT, "demo-storage-clear");
process.env.FUNCTIONS_EMULATOR = "true";
const config = require("../functions/lib/config");
const backend = require("../functions/lib/storageConnectionBackend");
const uid = `cleanup-${randomUUID()}`;
const user = config.db.collection("users").doc(uid);
const allowed = new Set([
	"registerEncryptedStorageConnection",
	"requestStorageClearOtp",
	"beginStorageClear",
	"resumeStorageClear",
	"finishStorageClear",
	"getEncryptedStorageCredentials",
]);
let scenario;
mock.method(config.auth, "verifyIdToken", async (token) => {
	assert.equal(token, "synthetic-identity");
	return { uid };
});
mock.method(config.auth, "getUser", async (id) => {
	assert.equal(id, uid);
	return { email: "cleanup@example.invalid", emailVerified: true };
});
mock.method(require("../functions/lib/utils"), "sendEmail", async (email) => {
	scenario.otp = email.text.match(/\b\d{6}\b/)[0];
});
function send(response, status, body, type = "application/json") {
	response.writeHead(status, { "content-type": type });
	response.end(typeof body === "string" ? body : JSON.stringify(body));
}
async function handle(request, response) {
	response.setHeader("Access-Control-Allow-Origin", "*");
	response.setHeader(
		"Access-Control-Allow-Headers",
		"content-type,authorization",
	);
	response.setHeader("Access-Control-Allow-Methods", "GET,POST,DELETE,OPTIONS");
	if (request.method === "OPTIONS") return send(response, 204, "");
	const url = new URL(request.url, "http://127.0.0.1");
	const chunks = [];
	for await (const chunk of request) chunks.push(chunk);
	const raw = Buffer.concat(chunks).toString();
	const data = raw ? JSON.parse(raw) : {};
	if (url.pathname === "/seed") {
		scenario = {
			...data,
			files: new Map(),
			calls: [],
			batches: [],
			deletes: 0,
			failed: false,
			polls: 0,
			otp: null,
		};
		for (let i = 0; i < 250; i++) {
			const logical = `o-${i.toString(16).padStart(64, "0")}`;
			scenario.files.set(`object-${i}`, {
				id: `object-${i}`,
				name: `bk1-${data.library}-${logical}`,
				appProperties: { library: data.library, protocol: "1", logical },
			});
		}
		for (let i = 0; i < 3; i++) {
			const name = i
				? `metadata-index-v3-page-${i}.json`
				: "metadata-index-v3.json";
			scenario.files.set(`index-${i}`, {
				id: `index-${i}`,
				name: `bk1-${data.library}-${name}`,
				appProperties: { indexLibrary: data.library },
			});
		}
		scenario.files.set("foreign", {
			id: "foreign",
			name: "untouched",
			appProperties: { library: "f".repeat(64) },
		});
		return send(response, 200, {});
	}
	if (url.pathname === "/stats")
		return send(response, 200, {
			calls: scenario.calls,
			batches: scenario.batches,
			deletes: scenario.deletes,
			remaining: scenario.files.size - 1,
			foreign: scenario.files.has("foreign"),
			otp: scenario.otp,
			polls: scenario.polls,
		});
	if (url.pathname === "/restore-metadata") {
		scenario.metadataOffline = false;
		return send(response, 200, {});
	}
	if (url.pathname.startsWith("/metadata/")) {
		if (scenario.metadataOffline) return send(response, 503, { error: "unavailable" });
		const snapshot = await user
			.collection("storage_connections")
			.doc(url.pathname.split("/").pop())
			.get();
		return send(response, 200, snapshot.exists ? snapshot.data() : null);
	}
	if (url.pathname.startsWith("/call/")) {
		const name = url.pathname.split("/").pop();
		assert(allowed.has(name));
		scenario.calls.push(name);
		if (scenario.mode === "missingResume" && name === "resumeStorageClear") {
			// Firebase reports a missing endpoint with failed CORS as internal on web.
			return send(response, 500, { error: "internal" });
		}
		const result = await backend[name].run({
			auth: { uid, token: {} },
			data,
			rawRequest: { get: () => "Bearer synthetic-identity" },
		});
		if (
			!scenario.failed &&
			((["lostBegin", "missingResume"].includes(scenario.mode) &&
				name === "beginStorageClear") ||
				(scenario.mode === "lostFinishOffline" && name === "finishStorageClear"))
		) {
			scenario.failed = true;
			if (scenario.mode === "lostFinishOffline") scenario.metadataOffline = true;
			return send(response, 503, { error: "unavailable" });
		}
		return send(response, 200, result);
	}
	assert.equal(url.pathname, "/provider");
	const target = new URL(data.url);
	assert(
		[
			"www.googleapis.com",
			"api.dropboxapi.com",
			"dav.example.invalid",
		].includes(target.hostname),
	);
	if (target.hostname === "www.googleapis.com") {
		if (data.method === "GET") {
			assert.equal(target.pathname, "/drive/v3/files");
			assert.equal(target.searchParams.get("spaces"), "appDataFolder");
			assert.equal(target.searchParams.has("pageToken"), false);
			const key = target.searchParams.get("q").includes("key='indexLibrary'")
				? "indexLibrary"
				: "library";
			assert(
				target.searchParams.get("q").includes(`value='${scenario.library}'`),
			);
			return send(response, 200, {
				status: 200,
				body: JSON.stringify({
					files: [...scenario.files.values()]
						.filter((f) => f.appProperties[key] === scenario.library)
						.slice(0, 100),
				}),
			});
		}
		assert.equal(target.pathname, "/batch/drive/v3");
		assert.equal(data.method, "POST");
		const contentType = Object.entries(data.headers).find(
			([name]) => name.toLowerCase() === "content-type",
		)[1];
		const boundary = contentType.split("boundary=")[1];
		const parts = data.body.split(`--${boundary}`).slice(1, -1);
		assert(parts.length > 1 && parts.length <= 100);
		const fail = scenario.mode === "partial" && scenario.batches.length === 1;
		scenario.batches.push(parts.length);
		let body = "";
		parts.forEach((part, i) => {
			const contentId = part.match(/Content-ID: <([^>]+)>/)[1];
			const path = part.match(/DELETE (\S+) HTTP\/1.1/)[1];
			const id = path.split("/").pop();
			assert(id !== "foreign" && scenario.files.has(id));
			const failed = fail && i === parts.length - 1;
			if (!failed) {
				scenario.files.delete(id);
				scenario.deletes++;
			}
			body += `--result\r\nContent-Type: application/http\r\nContent-ID: <response-${contentId}>\r\n\r\nHTTP/1.1 ${failed ? "503 Unavailable" : "204 No Content"}\r\n\r\n\r\n`;
		});
		body += "--result--\r\n";
		return send(response, 200, {
			status: 200,
			body,
			headers: { "content-type": "multipart/mixed; boundary=result" },
		});
	}
	if (target.hostname === "api.dropboxapi.com") {
		const input = JSON.parse(data.body);
		if (target.pathname.endsWith("/delete_batch")) {
			assert.deepEqual(input.entries, [
				{ path: `/betterkeep-v1/${scenario.library}` },
			]);
			return send(response, 200, {
				status: 200,
				body: JSON.stringify({
					".tag": "async_job_id",
					async_job_id: "cleanup",
				}),
			});
		}
		assert.equal(target.pathname, "/2/files/delete_batch/check");
		assert.equal(input.async_job_id, "cleanup");
		scenario.polls++;
		if (scenario.polls === 1)
			return send(response, 200, {
				status: 200,
				body: '{".tag":"in_progress"}',
			});
	} else {
		assert.equal(data.method, "DELETE");
		assert(target.pathname.endsWith(`/BetterKeep/${scenario.library}/`));
	}
	scenario.deletes += scenario.files.size - 1;
	for (const key of scenario.files.keys())
		if (key !== "foreign") scenario.files.delete(key);
	return send(response, 200, {
		status: target.hostname === "api.dropboxapi.com" ? 200 : 204,
		body:
			target.hostname === "api.dropboxapi.com"
				? '{".tag":"complete","entries":[{".tag":"success"}]}'
				: "",
	});
}
async function main() {
	await user.set({});
	for (const device of ["device", "other"])
		await user.collection("devices").doc(device).set({ status: "approved" });
	const server = createServer((req, res) =>
		handle(req, res).catch((error) => {
			if (error.code) return send(res, 400, { error: error.code, details: error.details });
			console.error(error);
			send(res, 500, { error: "internal" });
		}),
	);
	try {
		await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
		const port = server.address().port;
		const args = [
			"tool/run_flutter_web_integration.mjs",
			"integration_test/storage_clear_test.dart",
			`--dart-define=STORAGE_CLEAR_TEST_PORT=${port}`,
		];
		const child = spawn(process.execPath, args, {
			stdio: "inherit",
			env: process.env,
		});
		const code = await new Promise((resolve, reject) => {
			child.on("error", reject);
			child.on("exit", resolve);
		});
		if (code !== 0) throw new Error(`Browser cleanup E2E failed (${code})`);
	} finally {
		server.closeAllConnections();
		await new Promise((resolve) => server.close(resolve));
		await config.db.recursiveDelete(user);
		mock.restoreAll();
		await config.app.delete();
	}
}
main().catch((error) => {
	console.error(error);
	process.exitCode = 1;
});
