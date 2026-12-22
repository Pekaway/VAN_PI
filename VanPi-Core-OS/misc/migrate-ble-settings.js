'use strict';

const fs = require('node:fs');
const path = require('node:path');

const [pekawayDir, userDir, stageDir, runtimeRegistry] = process.argv.slice(2);
const powerUnitProfile = 'pekaway-power-unit';
const mopekaKey = 'vanpi.runtime.scopes.mopeka_userflow_cded073b50fbd265.mopekaSensors';
const bottlePresets = {
    '5kg': [36, 240], '6kg': [38, 175], '8kg': [37, 225],
    '11kg': [38, 370], '33kg': [55, 830], custom: [0, 300],
};
const writes = new Map();

function readText(file) {
    try {
        return fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '');
    } catch (error) {
        if (error.code !== 'ENOENT') throw error;
        return undefined;
    }
}

function readJson(file) {
    const text = readText(file);
    if (text === undefined) return undefined;
    try {
        return JSON.parse(text);
    } catch {
        throw new Error(`Invalid JSON in ${file}`);
    }
}

function object(value) {
    return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function macAddress(value) {
    const text = typeof value === 'string' ? value.trim() : '';
    if (!/^(?:[\da-f]{12}|[\da-f]{2}(?:([:-])[\da-f]{2})(?:\1[\da-f]{2}){4})$/i.test(text)) return null;
    return text.replace(/[:-]/g, '').toUpperCase().match(/../g).join(':');
}

function readMopeka(settings) {
    const contexts = settings.contextStorage || {};
    const defaultName = typeof contexts.default === 'string' ? contexts.default : 'default';
    const defaultStore = contexts[defaultName];
    const stores = [defaultStore, ...Object.values(contexts)];
    const roots = new Set(stores.filter(store => store?.module === 'localfilesystem').map(store =>
        path.resolve(path.dirname(userDir), store.config?.dir || userDir, store.config?.base || 'context')));
    roots.add(path.join(userDir, 'context'));
    for (const root of roots) {
        const saved = readJson(path.join(root, 'global', 'global.json'));
        const legacy = saved?.[mopekaKey] ?? mopekaKey.split('.').reduce((value, key) => value?.[key], saved);
        if (Array.isArray(legacy)) return legacy;
        if (legacy !== undefined) throw new Error('Invalid legacy Mopeka settings in Node-RED context');
    }
    return [];
}

function stage(file, old, updated) {
    if (JSON.stringify(old) === JSON.stringify(updated)) return;
    const target = fs.existsSync(file) ? fs.realpathSync(file) : file;
    writes.set(target, updated);
}

function saveSettings(file, old, values, field) {
    if (old !== undefined || Object.keys(values).length) {
        stage(file, old, { ...old, version: 1, [field]: values });
    }
}

function settingsValues(file, field) {
    const saved = readJson(file);
    if (saved !== undefined && (saved?.version !== 1 || !object(saved[field]))) {
        throw new Error(`Invalid ${field} in ${file}`);
    }
    return [saved, { ...saved?.[field] }];
}

function migrate() {
    if (!pekawayDir || !userDir || !stageDir) throw new Error('Missing BLE migration paths');
    const oldFlow = readJson(path.join(userDir, 'flows_pekaway.json'));
    const flowRegistry = oldFlow?.filter(node => node.type === 'global-config')
        .flatMap(node => node.env || []).find(entry => entry.name === 'BLE_DEVICE_REGISTRY');
    const customRegistry = flowRegistry?.value || runtimeRegistry || process.env.BLE_DEVICE_REGISTRY;
    const registry = path.resolve(path.dirname(pekawayDir), customRegistry || path.join(pekawayDir, 'ble_devices.json'));
    const directory = path.dirname(registry);
    const oldRegistry = readJson(registry);
    const saved = oldRegistry !== undefined || customRegistry
        ? oldRegistry : readJson(path.join(userDir, 'ble-manager', 'devices.json'));
    if (saved !== undefined && (saved?.version !== 1 || !object(saved.devices))) {
        throw new Error('Invalid existing BLE registry');
    }
    const devices = Object.create(null);
    for (const [key, record] of Object.entries(saved?.devices || {})) {
        const mac = macAddress(key);
        if (!mac || !object(record) || typeof record.profile?.id !== 'string') {
            throw new Error('Invalid device in existing BLE registry');
        }
        const previous = devices[mac];
        if (previous && previous.profile.id !== record.profile.id) {
            throw new Error('Conflicting profiles for a duplicate BLE address');
        }
        devices[mac] = key === mac ? { ...previous, ...record } : { ...record, ...previous };
    }

    const imported = new Map();
    function add(mac, id, manufacturer, label, name, requiresConnection = false) {
        if (!mac || devices[mac]) return;
        devices[mac] = {
            displayName: (name || label).slice(0, 80),
            name: '', timestamp: 0, rssi: null, key: '',
            profile: { id, manufacturer, label, requiresConnection, requiresKey: false },
        };
        imported.set(id, (imported.get(id) || 0) + 1);
    }
    const legacyText = file => readText(path.join(directory, file)) ?? readText(path.join(pekawayDir, file));
    const enabled = value => String(value ?? '').trim().toLowerCase() === 'true';
    const ruuviFile = path.join(directory, 'ruuvi_settings.json');
    const [oldRuuvi, bindings] = settingsValues(ruuviFile, 'bindings');
    const legacyRuuvi = saved?.ruuviImported !== true || oldRuuvi === undefined
        ? JSON.parse(legacyText('ruuvitags.json')?.trim() || '[]') : [];
    if (!Array.isArray(legacyRuuvi)) throw new Error('Invalid legacy Ruuvi registry');
    const usedSlots = new Set(Object.values(bindings).map(binding => binding.index));
    for (const entry of legacyRuuvi) {
        const mac = macAddress(entry?.mac);
        if (!mac) continue;
        const index = entry.index;
        const hasSlot = Number.isSafeInteger(index) && index >= 0;
        if (saved?.ruuviImported !== true) {
            const name = hasSlot ? legacyText(`ruuvitag_${index}_name`)?.trim() : '';
            add(mac, 'ruuvi', 'RuuviTag', 'RuuviTag', name || (typeof entry.ruuvi === 'string' && entry.ruuvi));
        }
        if (devices[mac]?.profile.id === 'ruuvi' && hasSlot && !usedSlots.has(index) && !Object.hasOwn(bindings, mac)
            && (saved?.ruuviImported !== true || oldRuuvi === undefined)) {
            const offset = Number(legacyText(`ruuvitag_${index}_offset`) || 0);
            bindings[mac] = { index, offset: Number.isFinite(offset) ? offset : 0 };
            usedSlots.add(index);
        }
    }
    saveSettings(ruuviFile, oldRuuvi, bindings, 'bindings');

    const mopekaFile = path.join(directory, 'mopeka_settings.json');
    const [oldMopeka, profiles] = settingsValues(mopekaFile, 'profiles');
    if (saved?.mopekaImported !== true || oldMopeka === undefined) {
        const settings = require(path.join(userDir, 'settings.js'));
        for (const entry of readMopeka(settings)) {
            const mac = macAddress(entry?.mac);
            if (!mac) continue;
            if (saved?.mopekaImported !== true) {
                const name = typeof entry.name === 'string' ? entry.name.trim() : '';
                add(mac, 'mopeka', 'Mopeka', 'Pro Check', name || 'Mopeka Pro');
            }
            if (devices[mac]?.profile.id !== 'mopeka' || Object.hasOwn(profiles, mac)) continue;
            const bottleType = Object.hasOwn(bottlePresets, entry.bottleType) ? entry.bottleType : '11kg';
            const calibrated = Number.isFinite(entry.emptyMm) && entry.emptyMm >= 0
                && Number.isFinite(entry.fullMm) && entry.fullMm > entry.emptyMm;
            const [emptyMm, fullMm] = calibrated ? [entry.emptyMm, entry.fullMm] : bottlePresets[bottleType];
            const butanePercent = Math.min(100, Math.max(0, Number(entry.butanePercent) || 0));
            profiles[mac] = { bottleType, emptyMm, fullMm, butanePercent };
        }
    }
    saveSettings(mopekaFile, oldMopeka, profiles, 'profiles');

    if (saved?.mpptImported !== true && enabled(legacyText('mppt'))) {
        add(macAddress(legacyText('MACmppt')), 'pekaway-mppt', 'Pekaway', 'MPPT', 'Pekaway MPPT', true);
    }
    if (saved?.bmsGokImported !== true) {
        const firstMac = file => macAddress(legacyText(file)?.trim().split(/\s+/)[0]);
        const flybat = legacyText('btbms_type')?.trim().toLowerCase() === 'sv-fb';
        const label = flybat ? 'Supervolt / Flybat' : 'JBD BMS';
        add(firstMac('MACbtbat'), flybat ? 'supervolt-flybat' : 'jbd', label, label, label, true);
        add(firstMac('MACbtscale'), 'gok-senso4s', 'GOK', 'Senso4s', 'GOK Senso4s');
    }

    // The registry manager rewrites only its own import flags, so keep this one separately.
    const powerMarker = path.join(directory, '.power-unit-registry-imported');
    const powerImported = readJson(powerMarker);
    if (powerImported !== true) {
        const powerFile = path.join(pekawayDir, 'pu_settings.json');
        const power = readJson(powerFile);
        if (power !== undefined && !object(power)) throw new Error('Invalid Power Unit settings');
        let address = Object.keys(devices).find(mac => devices[mac].profile.id === powerUnitProfile);
        const previous = macAddress(power?.address);
        if (previous && !address && power.managedByBleRegistry !== true && !devices[previous]) {
            add(previous, powerUnitProfile, 'Pekaway', 'Power Unit', 'Pekaway Power Unit', true);
            address = previous;
        }
        if (address && power) stage(powerFile, power, { ...power, address, managedByBleRegistry: true });
    }

    stage(registry, oldRegistry, {
        ...saved, version: 1, ruuviImported: true, mopekaImported: true,
        mpptImported: true, bmsGokImported: true, devices,
    });
    stage(powerMarker, powerImported, true);

    const manifest = [];
    for (const [target, value] of writes) {
        const prepared = path.join(stageDir, `ble-migration-${manifest.length / 2}.json`);
        fs.writeFileSync(prepared, JSON.stringify(value, null, 2) + '\n', { mode: 0o600 });
        manifest.push(prepared, target);
    }
    fs.writeFileSync(path.join(stageDir, 'ble-migration'), manifest.join('\0') + (manifest.length ? '\0' : ''), { mode: 0o600 });
    console.log(`Prepared BLE registry with ${Object.keys(devices).length} devices.`);
    for (const [id, count] of imported) console.log(`Migrated ${count} ${id} device(s).`);
}

try {
    migrate();
} catch (error) {
    console.error(`BLE migration: ${error.message}`);
    process.exitCode = 1;
}
