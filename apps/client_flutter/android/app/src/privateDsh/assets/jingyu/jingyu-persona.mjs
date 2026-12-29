// Registered with a derived id only. Never put persona text in a public
// preset document. No template interpolation or runtime context injection.
const prompts = new Map()

export function installLiteral(id, prompt) {
  prompts.set(id, prompt)
  return () => { if (prompts.get(id) === prompt) prompts.delete(id) }
}

export const inject = ['systemPrompt']

export function apply(ctx, { preset }) {
  if (!prompts.has(preset)) throw new Error('missing local binding')
  ctx.systemPrompt.section({
    name: 'deployment:persona-prefix',
    order: ctx.systemPrompt.getSectionOrder('DEPLOYMENT_PERSONA_PREFIX'),
    text: () => {
      const value = prompts.get(preset)
      if (!value) throw new Error('retired local binding')
      return value
    },
    interpolate: false,
    complete: true,
  })
  ctx.systemPrompt.suppressRuntimeContext()
}
