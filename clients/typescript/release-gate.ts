// The app side of gpu-wake's release contract (docs/integrating-apps.md): refuse a release while
// work is in flight, and refuse new work while a release runs. Both refusals throw Busy (status
// 409). No dependencies; runs on Node 22+ with type stripping. Copy this file into your app.

export class Busy extends Error {
	readonly status = 409;
}

export class ReleaseGate {
	private releasing = false;
	private admitted = 0;
	private releasingMessage: string;
	private busyMessage: string;

	constructor(messages: { releasing?: string; busy?: string } = {}) {
		this.releasingMessage = messages.releasing ?? "GPU is being released. Try again shortly.";
		this.busyMessage = messages.busy ?? "Busy. Wait for the current work to finish first.";
	}

	get isReleasing(): boolean {
		return this.releasing;
	}

	// Throw Busy while a release runs. For apps that track work in flight themselves.
	ensureOpen(): void {
		if (this.releasing) throw new Busy(this.releasingMessage);
	}

	// Admit one piece of work; a release is refused until it settles.
	async admit<T>(work: () => Promise<T>): Promise<T> {
		this.ensureOpen();
		this.admitted++;
		try {
			return await work();
		} finally {
			this.admitted--;
		}
	}

	// Run unload with new work refused. busy is checked once admission is closed.
	async release<T>(unload: () => Promise<T>, busy: () => boolean | Promise<boolean> = () => false): Promise<T> {
		if (this.releasing || this.admitted) throw new Busy(this.busyMessage);
		this.releasing = true;
		try {
			if (await busy()) throw new Busy(this.busyMessage);
			return await unload();
		} finally {
			this.releasing = false;
		}
	}
}
