import assert from "node:assert/strict";
import { test } from "node:test";
import { Busy, ReleaseGate } from "./release-gate.ts";

test("release runs unload and reopens admission", async () => {
	const gate = new ReleaseGate();
	assert.equal(await gate.release(async () => "freed"), "freed");
	assert.equal(gate.isReleasing, false);
	assert.equal(await gate.admit(async () => 1), 1);
});

test("release is refused while work is admitted, and when busy", async () => {
	const gate = new ReleaseGate({ busy: "busy" });
	let finish!: () => void;
	const work = gate.admit(() => new Promise<void>((resolve) => { finish = resolve; }));
	await assert.rejects(gate.release(async () => {}), (e: unknown) => e instanceof Busy && e.status === 409 && e.message === "busy");
	finish();
	await work;
	let unloaded = false;
	await assert.rejects(gate.release(async () => { unloaded = true; }, () => true), Busy);
	assert.equal(unloaded, false);
	assert.equal(gate.isReleasing, false);
});

test("work is refused while a release runs, including a pending busy check", async () => {
	const gate = new ReleaseGate({ releasing: "releasing" });
	let answer!: (busy: boolean) => void;
	const release = gate.release(async () => "freed", () => new Promise<boolean>((resolve) => { answer = resolve; }));
	await assert.rejects(gate.admit(async () => {}), (e: unknown) => e instanceof Busy && e.message === "releasing");
	assert.throws(() => gate.ensureOpen(), Busy);
	answer(false);
	assert.equal(await release, "freed");
	gate.ensureOpen();
});

test("a failed unload reopens admission", async () => {
	const gate = new ReleaseGate();
	await assert.rejects(gate.release(async () => { throw new Error("driver"); }), /driver/);
	assert.equal(gate.isReleasing, false);
});
