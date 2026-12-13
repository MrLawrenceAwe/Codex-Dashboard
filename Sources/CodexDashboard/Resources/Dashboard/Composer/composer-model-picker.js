const composerModelPicker = (() => {
  const { isVisible } = domUtils;
  const waitFor = async (value, isCurrent, timeout = 1200) => {
    const result = await domUtils.waitFor(
      () => !isCurrent() || value(),
      { timeout, interval: 25 },
    );
    return isCurrent() ? result : null;
  };

  function isAvailable(element) {
    return isVisible(element)
      && !element.closest('[inert], [hidden], [aria-hidden="true"]')
      && !element.matches('[disabled], [data-disabled], [aria-disabled="true"]');
  }

  const picker = () => [...document.querySelectorAll('[data-model-picker-view]')]
    .find(isAvailable);

  function modelPickerTrigger() {
    return codexUIContracts.modelPickerTrigger(dashboardElements.elementIDs.promptDialog);
  }

  async function openIntelligenceMenu(isCurrent) {
    if (!isCurrent()) return null;
    const visibleMenu = picker;
    let openMenu = visibleMenu();
    if (openMenu) return openMenu;
    let trigger = modelPickerTrigger();
    if (!trigger) return null;
    if (trigger.getAttribute('aria-expanded') === 'true') {
      openMenu = await waitFor(visibleMenu, isCurrent, 400);
      if (openMenu) return openMenu;
      if (!isCurrent()) return null;
      document.body.click();
      await waitFor(() => modelPickerTrigger()?.getAttribute('aria-expanded') !== 'true', isCurrent, 300);
      if (!isCurrent()) return null;
      trigger = modelPickerTrigger();
      if (!trigger) return null;
    }
    trigger.dispatchEvent(new PointerEvent('pointerdown', {
      bubbles: true, button: 0, pointerType: 'mouse',
    }));
    if (!isCurrent()) return null;
    trigger.click();
    return waitFor(visibleMenu, isCurrent);
  }

  function matchesLabel(element, label, format = value => value) {
    const expected = format(label);
    return format(element.getAttribute('aria-label') || '') === expected
      || [element, ...element.querySelectorAll('*')].some((node) => (
        format(node.textContent.trim().replace(/\s+/g, ' ')) === expected
      ));
  }

  async function openCompactMenu(isCurrent) {
    const menu = await openIntelligenceMenu(isCurrent);
    if (!isCurrent()) return null;
    if (!menu || menu.dataset.modelPickerView === 'simple') return menu;
    const selected = [...menu.querySelectorAll('[role="menuitemradio"][aria-checked="true"]')]
      .find(isAvailable);
    if (!selected) return null;
    selected.click();
    return waitFor(() => picker()?.dataset.modelPickerView === 'simple' && picker(), isCurrent);
  }

  async function selectModel(label, isCurrent) {
    let menu = await openIntelligenceMenu(isCurrent);
    if (!menu || !isCurrent()) return false;
    if (menu.dataset.modelPickerView !== 'advanced') {
      const toggle = menu.querySelector('[data-model-picker-view-toggle]');
      if (!isAvailable(toggle)) return false;
      toggle.click();
      menu = await waitFor(() => picker()?.dataset.modelPickerView === 'advanced' && picker(), isCurrent);
    }
    if (!menu || !isCurrent()) return false;
    const format = value => composerPresets.formatModelLabel(value).toLowerCase();
    const option = [...menu.querySelectorAll('[role="menuitemradio"]')].find((candidate) => (
      isAvailable(candidate) && matchesLabel(candidate, label, format)
    ));
    if (!option) return false;
    // Locked rows open purchase/access dialogs rather than selecting a model.
    const description = option.getAttribute('aria-describedby')?.split(/\s+/)
      .map((id) => document.getElementById(id)?.textContent || '').join(' ');
    if (/locked/i.test(description || '')) return false;
    option.click();
    return Boolean(await waitFor(() => picker()?.dataset.modelPickerView === 'simple', isCurrent));
  }

  async function selectEffort(effort, isCurrent) {
    const target = effort;
    const order = COMPOSER_PRESET_SCHEMA.reasoningEfforts;
    if (!order.includes(target)) return false;
    for (let step = 0; step < order.length; step += 1) {
      if (!isCurrent()) return false;
      const current = modelPickerTrigger()?.dataset.selectedReasoningEffort;
      if (current === target) return true;
      if (!order.includes(current)) return false;
      const menu = await openCompactMenu(isCurrent);
      if (!isCurrent()) return false;
      const slider = menu?.querySelector('[data-reasoning-slider]');
      if (!isAvailable(slider)) return false;
      const key = order.indexOf(current) < order.indexOf(target) ? 'ArrowRight' : 'ArrowLeft';
      slider.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true }));
      if (!await waitFor(() => modelPickerTrigger()?.dataset.selectedReasoningEffort !== current, isCurrent)) {
        return false;
      }
    }
    return modelPickerTrigger()?.dataset.selectedReasoningEffort === target;
  }

  async function selectSpeed(speed, isCurrent) {
    const menu = await openCompactMenu(isCurrent);
    if (!menu || !isCurrent()) return false;
    const toggle = [...menu.querySelectorAll('[role="menuitemcheckbox"]')]
      .find((candidate) => isAvailable(candidate)
        && /^Enable (fast|standard) mode$/.test(candidate.getAttribute('aria-label') || ''));
    if (toggle) {
      const checked = speed === 'fast' ? 'true' : 'false';
      if (toggle.getAttribute('aria-checked') !== checked) toggle.click();
      return Boolean(await waitFor(() => toggle.isConnected && toggle.getAttribute('aria-checked') === checked, isCurrent));
    }
    // Accounts with more speed tiers expose a Speed flyout in the same compact view.
    const item = [...menu.querySelectorAll('[role="menuitem"]')]
      .find((candidate) => isAvailable(candidate)
        && candidate.getAttribute('aria-label')?.startsWith('Speed '));
    if (!item) return false;
    item.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, pointerType: 'mouse' }));
    const submenu = await waitFor(() => {
      const controlled = document.getElementById(item.getAttribute('aria-controls'));
      return item.getAttribute('aria-expanded') === 'true' && isAvailable(controlled) ? controlled : null;
    }, isCurrent);
    if (!submenu || !isCurrent()) return false;
    const label = composerPresets.label(composerPresets.speeds, speed);
    const option = [...submenu.querySelectorAll('[role^="menuitem"]')]
      .find((candidate) => isAvailable(candidate) && matchesLabel(candidate, label));
    if (!option) return false;
    option.click();
    await new Promise((resolve) => setTimeout(resolve, 25));
    return isCurrent();
  }

  async function applyPreset(preset, { isCurrent = () => true } = {}) {
    if (!isCurrent()) return false;
    if (!preset) return true;
    const modelLabel = preset.model && (composerPresets.modelLabel(preset.model) || preset.model);
    const selections = [
      [selectModel, modelLabel],
      [selectEffort, preset.reasoningEffort],
      [selectSpeed, preset.speed],
    ].filter(([, value]) => value);
    for (const [select, value] of selections) {
      if (!isCurrent() || !await select(value, isCurrent)) {
        if (isCurrent()) document.body.click();
        return false;
      }
    }
    if (!isCurrent()) return false;
    document.body.click();
    return true;
  }

  return { applyPreset };
})();
