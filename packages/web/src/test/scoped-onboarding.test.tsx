import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";

const { request } = vi.hoisted(() => ({ request: vi.fn() }));
vi.mock("@/lib/http", () => ({ httpFetch: request }));

import { ScopedWorkspace } from "@/components/workspaces/ScopedWorkspace";

afterEach(() => {
	cleanup();
	request.mockReset();
});

const origin = "https://honcho.example.test";

function connect(workspace = "one", token = "fixture") {
	fireEvent.change(screen.getByLabelText("Workspace ID"), { target: { value: workspace } });
	fireEvent.change(screen.getByLabelText("Workspace API token"), { target: { value: token } });
	fireEvent.click(screen.getByRole("button", { name: "Connect" }));
}

it("uses only the explicit workspace read and clears prior results on denial", async () => {
	request.mockResolvedValueOnce(Response.json({ items: [{ id: "alice-peer" }] }));
	request.mockResolvedValueOnce(new Response("", { status: 401 }));
	render(<ScopedWorkspace origin={origin} />);
	expect(request).not.toHaveBeenCalled();
	connect();
	await screen.findByText("alice-peer");
	expect(request).toHaveBeenCalledExactlyOnceWith(
		`${location.origin}/api/v3/workspaces/one/peers/list`,
		expect.objectContaining({
			method: "POST",
			body: "{}",
			redirect: "error",
			cache: "no-store",
			headers: expect.objectContaining({
				Authorization: "Bearer fixture",
				"X-Honcho-Upstream": origin,
			}),
		}),
	);
	fireEvent.click(screen.getByRole("button", { name: "Refresh" }));
	await screen.findByText(/token was rejected/i);
	expect(screen.queryByText("alice-peer")).toBeNull();
	expect(screen.getByLabelText("Workspace API token")).toHaveValue("");
});

it("does not fall back, persist a credential, or reuse another workspace's data", async () => {
	request.mockResolvedValueOnce(Response.json({ items: [{ id: "alice-peer" }] }));
	request.mockResolvedValueOnce(new Response("", { status: 403 }));
	const write = vi.spyOn(Storage.prototype, "setItem");
	try {
		render(<ScopedWorkspace origin={origin} />);
		connect();
		await screen.findByText("alice-peer");
		fireEvent.click(screen.getByRole("button", { name: "Disconnect" }));
		expect(screen.queryByText("alice-peer")).toBeNull();
		connect("two", "second");
		await screen.findByText(/token was rejected/i);
		expect(screen.queryByText("alice-peer")).toBeNull();
		expect(request).toHaveBeenCalledTimes(2);
		expect(request.mock.calls[1][0]).toContain("/workspaces/two/peers/list");
		expect(write).not.toHaveBeenCalled();
	} finally {
		write.mockRestore();
	}
});

it("rejects malformed or missing input and malformed successful responses", async () => {
	render(<ScopedWorkspace origin={origin} />);
	connect("bad/scope", "x");
	expect(request).not.toHaveBeenCalled();
	request.mockResolvedValueOnce(Response.json({ notItems: [] }));
	connect("one", "x");
	await waitFor(() => expect(screen.getByRole("alert")).toHaveTextContent(/could not verify/i));
	expect(screen.queryByRole("button", { name: "Refresh" })).toBeNull();
});
