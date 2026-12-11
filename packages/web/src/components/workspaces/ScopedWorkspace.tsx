import { type FormEvent, useCallback, useEffect, useRef, useState } from "react";
import { z } from "zod";
import { CONNECTION_TIMEOUT_MS } from "@/lib/config";
import { dispatchFor, PROXY_REJECT_HEADER } from "@/lib/dispatch";

const workspaceId = /^[A-Za-z0-9_-]{1,128}$/;
const peerPage = z.object({ items: z.array(z.object({ id: z.string().min(1) })).max(20) });
const RECHECK_MS = 30_000;

interface Connection {
	workspace: string;
	token: string;
}

/** Fixed-origin staging view. No global discovery, get-or-create, or shared query cache. */
export function ScopedWorkspace({ origin }: { origin: string }) {
	const [workspace, setWorkspace] = useState("");
	const [token, setToken] = useState("");
	const [connection, setConnection] = useState<Connection | null>(null);
	const [peers, setPeers] = useState<string[] | null>(null);
	const [error, setError] = useState("");
	const [checking, setChecking] = useState(false);
	const pending = useRef<AbortController | null>(null);

	const connect = useCallback(
		async (candidate: Connection) => {
			if (pending.current) return;
			const request = new AbortController();
			pending.current = request;
			setChecking(true);
			setError("");
			let failure = "Could not verify workspace access. Try again.";
			try {
				const { baseUrl, fetch, headers } = dispatchFor({
					baseUrl: origin,
					token: candidate.token,
				});
				const res = await fetch(`${baseUrl}/v3/workspaces/${candidate.workspace}/peers/list`, {
					method: "POST",
					headers,
					body: "{}",
					redirect: "error",
					cache: "no-store",
					credentials: "omit",
					signal: AbortSignal.any([request.signal, AbortSignal.timeout(CONNECTION_TIMEOUT_MS)]),
				});
				if (!res.headers.has(PROXY_REJECT_HEADER) && (res.status === 401 || res.status === 403)) {
					failure =
						"The token was rejected for this workspace. Check the workspace ID and request a valid staging token.";
				}
				if (res.status !== 200 || res.headers.has(PROXY_REJECT_HEADER)) throw new Error();
				const { items } = peerPage.parse(await res.json());
				if (request.signal.aborted) return;
				setPeers(items.map(({ id }) => id));
				setConnection(candidate);
				setToken("");
			} catch {
				if (request.signal.aborted) return;
				setConnection(null);
				setPeers(null);
				setToken("");
				setError(failure);
			} finally {
				if (pending.current === request) {
					pending.current = null;
					setChecking(false);
				}
			}
		},
		[origin],
	);

	useEffect(() => () => pending.current?.abort(), []);
	useEffect(() => {
		if (!connection) return;
		const recheck = () => void connect(connection);
		const timer = window.setInterval(recheck, RECHECK_MS);
		window.addEventListener("focus", recheck);
		return () => {
			window.clearInterval(timer);
			window.removeEventListener("focus", recheck);
		};
	}, [connection, connect]);

	function submit(event: FormEvent<HTMLFormElement>) {
		event.preventDefault();
		const id = workspace.trim();
		const key = token.trim();
		if (!workspaceId.test(id) || !key || /\s/.test(key)) {
			setError("Enter a workspace ID (letters, numbers, underscores, or hyphens) and a token.");
			return;
		}
		void connect({ workspace: id, token: key });
	}

	function disconnect() {
		pending.current?.abort();
		pending.current = null;
		setChecking(false);
		setConnection(null);
		setPeers(null);
		setWorkspace("");
		setToken("");
		setError("");
	}

	return (
		<main className="mx-auto max-w-xl space-y-4 p-6">
			<h1 className="text-2xl font-semibold">OpenConcho · Workspace access</h1>
			<p>Read-only peer preview for {origin}. Tokens are kept in this tab only.</p>
			{error && <p role="alert">{error}</p>}
			{checking && <p role="status">Checking workspace access…</p>}
			{connection ? (
				<section className="space-y-3" aria-label="Verified workspace">
					<h2 className="text-lg font-semibold">{connection.workspace}</h2>
					<p>First 20 peers</p>
					{peers?.length ? (
						<ul>
							{peers.map((id) => (
								<li key={id}>{id}</li>
							))}
						</ul>
					) : (
						<p>No peers returned.</p>
					)}
					<div className="flex gap-4">
						<button
							type="button"
							className="underline"
							disabled={checking}
							onClick={() => void connect(connection)}
						>
							Refresh
						</button>
						<button type="button" className="underline" onClick={disconnect}>
							Disconnect
						</button>
					</div>
				</section>
			) : (
				<form className="space-y-3" onSubmit={submit} autoComplete="off">
					<label className="block" htmlFor="scoped-id">
						Workspace ID
					</label>
					<input
						className="block w-full rounded border p-2"
						id="scoped-id"
						value={workspace}
						onChange={(e) => setWorkspace(e.target.value)}
						disabled={checking}
						required
					/>
					<label className="block" htmlFor="scoped-token">
						Workspace API token
					</label>
					<input
						className="block w-full rounded border p-2"
						id="scoped-token"
						type="password"
						autoComplete="off"
						value={token}
						onChange={(e) => setToken(e.target.value)}
						disabled={checking}
						required
					/>
					<button type="submit" className="rounded border p-2" disabled={checking}>
						Connect
					</button>
				</form>
			)}
		</main>
	);
}
