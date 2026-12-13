const composerPresets = (() => {
  let models;
  const optionLabels = {
    low: 'Low',
    medium: 'Medium',
    high: 'High',
    xhigh: 'Extra high',
    max: 'Max',
    ultra: 'Ultra',
    standard: 'Standard',
    fast: 'Fast',
  };
  const reasoningEfforts = COMPOSER_PRESET_SCHEMA.reasoningEfforts
    .map((value) => [value, optionLabels[value]]);
  const speeds = COMPOSER_PRESET_SCHEMA.speeds.map((value) => [value, optionLabels[value]]);

  function label(options, value) {
    return options.find(([option]) => option === value)?.[1];
  }

  function reasoningLabel(value) {
    return label(reasoningEfforts, value) || value;
  }

  function formatModelLabel(name) {
    // The app server uses a hyphen after the GPT version where the picker uses a space.
    return name.replace(/^(GPT-\d+(?:\.\d+)?)-/i, '$1 ');
  }

  function modelLabel(id) {
    return label(models ?? [], id);
  }

  function defaultModel() {
    const id = COMPOSER_PRESET_SCHEMA.defaults.model;
    return modelLabel(id) ? id : '';
  }

  function modelOptions(selected) {
    return selectOptions([['', 'Use composer model'], ...(models ?? [])], selected);
  }

  function applyModels(catalog) {
    if (!Array.isArray(catalog)) return false;
    const options = catalog.map(({ modelID, displayName }) => [modelID, formatModelLabel(displayName)]);
    if (JSON.stringify(models) === JSON.stringify(options)) return false;
    models = options;
    document.querySelectorAll('select[data-composer-preset-field="model"]').forEach((select) => {
      const selected = select.value || (select.hasAttribute('data-preset-model-awaiting-default') ? defaultModel() : '');
      select.innerHTML = modelOptions(selected);
      select.removeAttribute('data-preset-model-awaiting-default');
    });
    return true;
  }

  function isValid(preset) {
    if (!preset || typeof preset !== 'object' || Array.isArray(preset)) return false;
    return (preset.model === undefined || (typeof preset.model === 'string' && Boolean(preset.model.trim())))
      && (preset.reasoningEffort === undefined || COMPOSER_PRESET_SCHEMA.reasoningEfforts.includes(preset.reasoningEffort))
      && (preset.speed === undefined || COMPOSER_PRESET_SCHEMA.speeds.includes(preset.speed));
  }

  function normalize(preset) {
    if (!isValid(preset)) return undefined;
    const normalized = {};
    if (preset.model) normalized.model = preset.model;
    if (preset.reasoningEffort) normalized.reasoningEffort = preset.reasoningEffort;
    if (preset.speed) normalized.speed = preset.speed;
    return Object.keys(normalized).length ? normalized : undefined;
  }

  function summary(preset) {
    if (!preset) return [];
    return [
      preset.model && (modelLabel(preset.model) || `Saved model · ${preset.model}`),
      label(reasoningEfforts, preset.reasoningEffort),
      label(speeds, preset.speed),
    ].filter(Boolean);
  }

  function selectOptions(options, selected) {
    const choices = selected && !options.some(([value]) => value === selected)
      ? [[selected, `Saved model · ${selected}`], ...options] : options;
    return choices.map(([value, optionLabel]) => (
      `<option value="${domUtils.escapeHTML(value)}"${value === selected ? ' selected' : ''}>${domUtils.escapeHTML(optionLabel)}</option>`
    )).join('');
  }

  function fieldsMarkup(preset, attributes) {
    const awaitingDefault = !models && !preset ? ' data-preset-model-awaiting-default' : '';
    const model = preset ? preset.model || '' : defaultModel();
    const modelField = `<label>Model<select data-composer-preset-field="model" ${attributes.model}${awaitingDefault}>${modelOptions(model)}</select></label>`;
    const otherFields = [
      ['reasoningEffort', 'Reasoning effort', reasoningEfforts],
      ['speed', 'Speed', speeds],
    ].map(([key, title, options]) => `<label>${title}<select data-composer-preset-field="${key}" ${attributes[key]}>${selectOptions(options, preset?.[key] || COMPOSER_PRESET_SCHEMA.defaults[key])}</select></label>`).join('\n');
    return modelField + otherFields;
  }

  function readFields(fields) {
    return normalize(Object.fromEntries(
      [...fields.querySelectorAll('[data-composer-preset-field]')]
        .filter((field) => field.value)
        .map((field) => [field.dataset.composerPresetField, field.value]),
    ));
  }

  return { applyModels, readFields, fieldsMarkup, formatModelLabel, isValid, label, modelLabel, normalize, reasoningLabel, speeds, summary };
})();
