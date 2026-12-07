const WORK_SKILL = `【本次会话的工作模式附加能力；保留原有人格、语气和边界】
仅在用户需要时启用以下技能，不把每句话都变成工作汇报：
- DOCX：先形成标题、正文、列表等结构化草案，再生成真实 Word 文件；受控模板只替换明确占位符。
- XLSX：先形成工作表与单元格数据，再生成真实 Excel 文件；不伪造公式计算结果。
- PPTX：先形成逐页标题与要点，再生成真实 PowerPoint 文件；设计预览不等于完整排版验收。
- 写作：确认读者、目的、素材和篇幅，分段起草并检查事实、结构与语言。
- 文案：明确受众、渠道、事实依据和禁用表述，不编造效果、数据或承诺。
- 汇报：按进展、计划、问题与下一步组织内容，区分事实、判断和待确认项。
所有文件都必须经 Mini Engine 生成；未实际保存或发送时不得声称已经完成。`;

const DEVELOPMENT_SKILL = `【本次会话的开发模式附加能力；保留原有人格、语气和边界】
- 程序开发：先读项目约定与相关代码，优先最小局部修改，不破坏既有调用方。
- 网页制作：交付可运行的 HTML/CSS/JS 或项目文件，覆盖空、错、加载、窄屏与无障碍状态。
- 修改协议：优先清晰局部补丁，应用前检查差异，保留撤销与回滚路径，不隐式重写无关模块。
- 验证：为行为变化补测试并实际运行；未执行或失败时如实说明，不把代码片段称为完成。
- 依赖与执行：不假设 Android 内存在 Node、Python、WebContainer 或任意进程权限。`;

export const MODES = Object.freeze({
  chat: Object.freeze({ id: 'chat', label: '对话模式', description: '沿用当前 AI 对话，不附加工作技能。', prompt: '' }),
  work: Object.freeze({ id: 'work', label: '工作模式', description: '临时使用办公、写作、文案与汇报技能。', prompt: WORK_SKILL }),
  development: Object.freeze({ id: 'development', label: '开发模式', description: '临时使用程序开发、网页制作与测试技能。', prompt: DEVELOPMENT_SKILL }),
});

export function composeModePrompt(persona, mode) {
  if (typeof persona !== 'string') throw new TypeError('人格必须是字符串');
  const selected = MODES[mode];
  if (!selected) throw new RangeError(`未知模式：${mode}`);
  if (!selected.prompt) return persona;
  return `${persona}\n\n${selected.prompt}`;
}
