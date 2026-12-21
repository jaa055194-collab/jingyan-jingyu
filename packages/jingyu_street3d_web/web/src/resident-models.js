// Only viewer-projected room references may enter this registry. Each load
// owns its slot by identity, including when the same digest is granted again.
export class ResidentModels {
  constructor(changed, release) {
    this.entries = new Map();
    this.changed = changed;
    this.release = release;
  }

  template(id, role) {
    return role === 'friend' ? this.entries.get(id)?.template ?? null : null;
  }

  async update(id, ref, load) {
    const previous = this.entries.get(id);
    const allowed = ref?.ownerId === id && /^[a-f0-9]{64}$/.test(ref?.modelId);
    if (allowed && previous?.modelId === ref.modelId) return;
    if (previous) {
      this.entries.delete(id);
      previous.controller.abort();
      if (previous.template) {
        this.changed(id);
        this.release(previous.template);
      }
    }
    if (!allowed) return;
    const entry = { modelId: ref.modelId, controller: new AbortController() };
    this.entries.set(id, entry);
    let template;
    try {
      template = await load(entry.controller.signal);
    } catch {
      if (this.entries.get(id) === entry) this.entries.delete(id);
      return;
    }
    if (this.entries.get(id) !== entry) {
      this.release(template);
      return;
    }
    entry.template = template;
    this.changed(id);
  }

  clear() {
    for (const id of this.entries.keys()) this.update(id, null);
  }
}
