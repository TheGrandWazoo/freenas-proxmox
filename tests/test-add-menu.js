// Test for #338: ui/truenas-storage.js moves the TrueNAS types to the SAN group
// of the PVE 9.3+ Add Storage menu, and never breaks the menu.
//
//   node tests/test-add-menu.js [path/to/pvemanagerlib.js]
//
// With a pvemanagerlib.js copied from a PVE 9.3+ node, PVE's real addActions
// and addCategories are tested as well.
'use strict';
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const ui = (name) => fs.readFileSync(path.join(__dirname, '..', 'ui', name), 'utf8');

// Loads our UI scripts the way index.html does. view = PVE.dc.StorageView's
// prototype, or undefined for a PVE without that class.
function load(view, scripts) {
    const warnings = [];
    const context = vm.createContext({
        PVE: {
            Utils: {
                storageSchema: { zfs: { name: 'ZFS over iSCSI', faIcon: 'building' } },
                format_storage_type: (type) => context.PVE.Utils.storageSchema[type]?.name ?? type,
            },
            SANUtils: { requiresText: () => '', setupBlocker: () => undefined },
            storage: { wizard: { SAN: { subject: (type) => type } } },
            dc: view ? { StorageView: { prototype: view } } : undefined,
        },
        Ext: {
            define: () => {},
            state: { Manager: { get: () => ({ storage: { 'Datastore.Allocate': 1 } }) } },
        },
        gettext: (text) => text,
        document: { createElement: () => ({}), head: { appendChild: () => {} } },
        console: { warn: (...args) => warnings.push(args) },
    });
    for (const script of scripts) {
        vm.runInContext(ui(script), context);
    }
    return { context, warnings };
}

const BOTH = ['truenas-multipath.js', 'truenas-storage.js']; // order on a real node

function test(name, fn) {
    fn();
    console.log(`PASS: ${name}`);
}

const other = (type) => ({ id: `type:${type}`, category: 'other', description: '', keywords: `${type} ` });

for (const scripts of [BOTH, [...BOTH].reverse()]) {
    test(`both types move to SAN (${scripts[0]} first)`, () => {
        const view = { addActions: () => ['zfs', 'truenas', 'truenas-multipath'].map(other) };
        load(view, scripts);
        const [zfs, base, multipath] = view.addActions();
        assert.deepStrictEqual(zfs, other('zfs'), 'other types must not change');
        for (const action of [base, multipath]) {
            assert.strictEqual(action.category, 'san');
            assert.ok(action.description);
            assert.match(action.keywords, /^truenas.* lun /);
        }
        assert.notStrictEqual(base.description, multipath.description);
        assert.match(view.addActions()[1].keywords, /^truenas {2}lun target zfs iscsi$/);
    });
}

test('PVE addActions keeps its this and arguments', () => {
    const view = { addActions(...args) { return [{ id: this.marker, args }]; } };
    load(view, BOTH);
    view.marker = 'x';
    assert.deepStrictEqual(view.addActions(1, 2), [{ id: 'x', args: [1, 2] }]);
});

test('PVE without StorageView or addActions still loads', () => {
    load(undefined, BOTH);
    const view = {};
    const { context } = load(view, BOTH);
    assert.deepStrictEqual(view, {});
    assert.ok(context.PVE.Utils.storageSchema.truenas);
});

test('unexpected addActions result is returned unchanged', () => {
    const view = { addActions: () => undefined };
    const { warnings } = load(view, BOTH);
    assert.strictEqual(view.addActions(), undefined);
    assert.strictEqual(warnings.length, 1);
});

const bundle = process.argv[2];
if (bundle) {
    test(`real PVE code: ${bundle}`, () => {
        const source = fs.readFileSync(bundle, 'utf8');
        const member = (name, end) => {
            const start = source.indexOf(`\n        ${name}: `);
            assert.notStrictEqual(start, -1, `${name} not found`);
            const stop = source.indexOf(end, start);
            return source.slice(start, stop + end.length);
        };
        const view = { pluginMetadata: {} };
        const { context } = load(undefined, []);
        const real = vm.runInContext(
            `({${member('addCategories', '\n        ],')}${member('addActions', '\n        },')}})`,
            context,
        );
        assert.ok(real.addCategories.some((category) => category.id === 'san'), 'no san group');

        Object.assign(view, real);
        context.PVE.dc = { StorageView: { prototype: view } };
        const find = (type) => view.addActions().find((action) => action.id === `type:${type}`);
        for (const script of BOTH) {
            if (script === 'truenas-storage.js') {
                assert.strictEqual(find('truenas-multipath').category, 'other');
            }
            vm.runInContext(ui(script), context);
        }
        assert.strictEqual(find('zfs').category, 'san');
        assert.strictEqual(find('truenas').category, 'san');
        assert.strictEqual(find('truenas-multipath').category, 'san');
    });
}

console.log('All Add Storage menu tests passed.');
