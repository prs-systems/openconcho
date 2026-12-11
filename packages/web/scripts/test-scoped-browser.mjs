// Chromium smoke against the actual candidate container. Playwright bridges
// HTTP inside Docker over `docker exec`, so no host port is exposed.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { chromium } from "@playwright/test";

const exec = promisify(execFile);
const [container] = process.argv.slice(2);
const token = process.env.FIXTURE_WORKSPACE_TOKEN;
assert(container?.startsWith("openconcho-cutover.") && token);
const browser = await chromium.launch();
const origin = "http://openconcho-fixture.invalid";
try {
	const page = await browser.newPage();
	const api = [];
	await page.route("**/*", async (route) => {
		const request = route.request();
		const url = new URL(request.url());
		if (url.origin !== origin) return route.abort();
		if (url.pathname.startsWith("/api/")) api.push(url.pathname);
		const params = ["exec", container, "curl", "-sS", "--max-time", "8", "-X", request.method()];
		for (const name of ["authorization", "content-type", "x-honcho-upstream"]) {
			const value = request.headers()[name];
			if (value) params.push("-H", `${name}: ${value}`);
		}
		if (request.postData()) params.push("--data", request.postData());
		params.push(
			"-w",
			"\n%{http_code}\n%{content_type}",
			`http://127.0.0.1:8080${url.pathname}${url.search}`,
		);
		let result;
		try {
			result = (await exec("docker", params, { encoding: "buffer", maxBuffer: 8 * 1024 * 1024 }))
				.stdout;
		} catch {
			// Never print command-line arguments containing fixture authorization.
			await route.abort();
			return;
		}
		const end = result.lastIndexOf(10);
		const status = result.lastIndexOf(10, end - 1);
		await route.fulfill({
			status: Number(result.subarray(status + 1, end)),
			contentType: result.subarray(end + 1).toString(),
			body: result.subarray(0, status),
		});
	});
	// Seed a stale legacy instance; direct navigation must not mount its router.
	await page.addInitScript(() => {
		localStorage.setItem(
			"openconcho:config",
			JSON.stringify({ baseUrl: "http://stale.invalid", token: "unused" }),
		);
	});
	await page.goto(`${origin}/workspaces/legacy`);
	await page.getByRole("heading", { name: /workspace access/i }).waitFor();
	assert.deepEqual(api, []);
	async function connect(workspace) {
		await page.getByLabel("Workspace ID").fill(workspace);
		await page.getByLabel("Workspace API token").fill(token);
		await page.getByRole("button", { name: "Connect", exact: true }).click();
	}
	await connect("one");
	await page.getByText("one-peer", { exact: true }).waitFor();
	await page.getByRole("button", { name: "Disconnect" }).click();
	await connect("two");
	await page
		.getByRole("alert")
		.filter({ hasText: /token was rejected/i })
		.waitFor();
	assert.equal(await page.getByText("one-peer", { exact: true }).count(), 0);
	assert.deepEqual(api, ["/api/v3/workspaces/one/peers/list", "/api/v3/workspaces/two/peers/list"]);
	assert.deepEqual(await page.evaluate(() => Object.keys(localStorage)), ["openconcho:config"]);
	console.log(
		"PASS: Chromium loaded the candidate bundle, ignored a stale instance, read the scoped peer, and cleared data on disconnect and denial.",
	);
} finally {
	await browser.close();
}
