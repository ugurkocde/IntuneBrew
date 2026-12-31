import test from 'node:test';
import assert from 'node:assert/strict';
import { readAllVersions, sendNotifications, synchronize } from '../.github/scripts/update_versions.mjs';
test('reads beyond the API row limit', async () => {
  const records=Array.from({length:1251},(_,id)=>({id}));
  const client={from:()=>({select:()=>({order:()=>({range:async (a,b)=>({data:records.slice(a,b+1),error:null})})})})};
  assert.equal((await readAllVersions(client)).length,1251);
});
test('database failures reject rather than pretending the table is empty', async () => {
  const client={from:()=>({select:()=>({order:()=>({range:async ()=>({data:null,error:new Error('denied')})})})})};
  await assert.rejects(readAllVersions(client), /denied/);
});
test('notification failure keeps a pending version for the next run', async () => {
  const rows=[{id:'a',app_name:'app',version:'1',created_at:'2026-01-01',notification_sent_at:'2026-01-01'}];
  const client={from:()=>({
    select:()=>({order:()=>({range:async (a,b)=>({data:structuredClone(rows.slice(a,b+1)),error:null})})}),
    insert:async row=>{rows.push({...row,id:'b',created_at:'2026-09-27'});return {error:null}},
    update:values=>({eq:async (_,id)=>{Object.assign(rows.find(r=>r.id===id),values);return {error:null}},in:async (_,ids)=>{rows.filter(r=>ids.includes(r.id)).forEach(r=>Object.assign(r,values));return {error:null}}}),
    delete:()=>({in:async ()=>({error:null})})
  })};
  await assert.rejects(synchronize(client,[{app_name:'app',version:'2'}],async()=>{throw new Error('unavailable')}),/unavailable/);
  assert.equal(rows[1].notification_sent_at,null);
  let delivered=0;
  await synchronize(client,[{app_name:'app',version:'2'}],async updates=>{delivered+=updates.length});
  assert.equal(delivered,1);
  assert.equal(rows.length,2);
  assert.ok(rows[1].notification_sent_at);
});

test('catch-up updates are sent in one digest, with bounded database acknowledgements', async () => {
  const rows=Array.from({length:225},(_,i)=>({id:String(i).padStart(3,'0'),app_name:`app${i}`,version:'2',created_at:'2026-09-27',notification_sent_at:null}));
  const acknowledgements=[];
  const client={from:()=>({
    select:()=>({order:()=>({range:async(a,b)=>({data:structuredClone(rows.slice(a,b+1)),error:null})})}),
    update:values=>({eq:async()=>({error:null}),in:async(_,ids)=>{acknowledgements.push(ids.length);rows.filter(r=>ids.includes(r.id)).forEach(r=>Object.assign(r,values));return {error:null}}})
  })};
  const calls=[];
  await synchronize(client,rows.map(r=>({app_name:r.app_name,version:r.version})),async updates=>{calls.push(updates.length)});
  assert.deepEqual(calls,[225]);
  assert.deepEqual(acknowledgements,[100,100,25]);
});

test('a run with no new versions still calls the API so vulnerability alerts are scanned', async () => {
  const rows=[{id:'a',app_name:'app',version:'1',created_at:'2026-01-01',notification_sent_at:'2026-01-01'}];
  const client={from:()=>({
    select:()=>({order:()=>({range:async(a,b)=>({data:structuredClone(rows.slice(a,b+1)),error:null})})}),
    update:values=>({eq:async(_,id)=>{Object.assign(rows.find(r=>r.id===id),values);return {error:null}},in:async()=>({error:null})})
  })};
  const calls=[];
  await synchronize(client,[{app_name:'app',version:'1'}],async updates=>{calls.push(updates)});
  assert.deepEqual(calls,[[]]);
});

const delivered = {
  success: true,
  message: 'Notification sent to 1 of 1 users about updates: app to version 3, app to version 4',
  results: [{success: true}],
  webhookResults: {sent: 1, total: 1}
};
const alertSummary = {scanned: 0, alertsSent: 0, errors: 0};
const masterAlerts = {kevAlerts: alertSummary, criticalAlerts: alertSummary};
const incompleteAlerts = {
  kevAlerts: {...alertSummary, scanned: 1, failed: 0, deferred: 1},
  criticalAlerts: {...alertSummary, failed: 0, deferred: 0}
};

function notificationRun(t, response, pending = true) {
  const rows = ['1', '2', '3', '4'].map(version => ({
    id: version,
    app_name: 'app',
    version,
    created_at: `2026-01-0${version}`,
    notification_sent_at: pending && (version === '3' || version === '4') ? null : '2026-01-05'
  }));
  const pendingRows = rows.filter(row => row.notification_sent_at === null);
  const client = {from: () => ({
    select: () => ({order: () => ({range: async (a, b) => ({data: structuredClone(rows.slice(a, b + 1)), error: null})})}),
    update: values => ({
      eq: async () => ({error: null}),
      in: async (_, ids) => {
        rows.filter(row => ids.includes(row.id)).forEach(row => Object.assign(row, values));
        return {error: null};
      }
    }),
    delete: () => ({in: async (_, ids) => {
      rows.splice(0, rows.length, ...rows.filter(row => !ids.includes(row.id)));
      return {error: null};
    }})
  })};
  const fetchMock = t.mock.method(globalThis, 'fetch', async () => response);
  const run = synchronize(client, [{app_name: 'app', version: '4'}], sendNotifications);
  return {run, rows, pendingRows, fetchMock};
}

test('a successful 200 acknowledges the app digest and prunes old history', async t => {
  const {run, rows, pendingRows} = notificationRun(t, Response.json({...delivered, ...masterAlerts}));
  await run;
  assert.ok(pendingRows.every(row => row.notification_sent_at));
  assert.deepEqual(rows.map(row => row.id), ['3', '4']);
});

test('a 502 acknowledges the delivered app digest and fails the run before pruning', async t => {
  const response = Response.json({...delivered, ...incompleteAlerts}, {status: 502});
  const {run, rows, pendingRows} = notificationRun(t, response);
  await assert.rejects(run, /Notification delivery failed \(502\); app updates delivered/);
  assert.ok(pendingRows.every(row => row.notification_sent_at));
  assert.equal(rows.length, 4);
});

const emptyResults = {success: true, results: [], webhookResults: {sent: 0, total: 0}};

test('a 200 without a delivery message acknowledges the digest and prunes old history', async t => {
  const {run, rows, pendingRows} = notificationRun(t, Response.json(emptyResults));
  await run;
  assert.ok(pendingRows.every(row => row.notification_sent_at));
  assert.deepEqual(rows.map(row => row.id), ['3', '4']);
});

test('a 502 without a delivery message acknowledges the digest and fails before pruning', async t => {
  const response = Response.json(emptyResults, {status: 502});
  const {run, rows, pendingRows} = notificationRun(t, response);
  await assert.rejects(run, /Notification delivery failed \(502\); app updates delivered/);
  assert.ok(pendingRows.every(row => row.notification_sent_at));
  assert.equal(rows.length, 4);
});

test('a 200 with delivery already recorded acknowledges the digest and prunes old history', async t => {
  const response = Response.json({...emptyResults, message: delivered.message, ...masterAlerts});
  const {run, rows, pendingRows} = notificationRun(t, response);
  await run;
  assert.ok(pendingRows.every(row => row.notification_sent_at));
  assert.deepEqual(rows.map(row => row.id), ['3', '4']);
});

test('a 502 with delivery already recorded acknowledges the digest and fails before pruning', async t => {
  const response = Response.json({...emptyResults, message: delivered.message, ...incompleteAlerts}, {status: 502});
  const {run, rows, pendingRows} = notificationRun(t, response);
  await assert.rejects(run, /Notification delivery failed \(502\); app updates delivered/);
  assert.ok(pendingRows.every(row => row.notification_sent_at));
  assert.equal(rows.length, 4);
});

for (const [description, message] of [
  ['no subscribers', 'No users to notify'],
  ['subscribers without email addresses',
    'No users found with email addresses. Users need to update their notification preferences to receive emails.']
]) {
  test(`a 200 with ${description} acknowledges the app digest and prunes old history`, async t => {
    const {run, rows, pendingRows} = notificationRun(t, Response.json({message, ...masterAlerts}));
    await run;
    assert.ok(pendingRows.every(row => row.notification_sent_at));
    assert.deepEqual(rows.map(row => row.id), ['3', '4']);
  });

  test(`a 502 with ${description} acknowledges the app digest and fails the run before pruning`, async t => {
    const response = Response.json({message, ...incompleteAlerts}, {status: 502});
    const {run, rows, pendingRows} = notificationRun(t, response);
    await assert.rejects(run, /Notification delivery failed \(502\); app updates delivered/);
    assert.ok(pendingRows.every(row => row.notification_sent_at));
    assert.equal(rows.length, 4);
  });
}

const noUpdates = {
  success: true,
  message: 'No app updates provided',
  results: [],
  webhookResults: {sent: 0, total: 0}
};

test('a 200 with no pending versions still scans for alerts and prunes old history', async t => {
  const {run, rows, fetchMock} = notificationRun(t, Response.json({...noUpdates, ...masterAlerts}), false);
  await run;
  assert.deepEqual(JSON.parse(fetchMock.mock.calls[0].arguments[1].body), {updates: []});
  assert.deepEqual(rows.map(row => row.id), ['3', '4']);
});

test('a vulnerability-only 502 fails the run when there are no pending versions', async t => {
  const response = Response.json({...noUpdates, ...incompleteAlerts}, {status: 502});
  const {run, rows, fetchMock} = notificationRun(t, response, false);
  await assert.rejects(run, /Notification delivery failed \(502\)/);
  assert.deepEqual(JSON.parse(fetchMock.mock.calls[0].arguments[1].body), {updates: []});
  assert.equal(rows.length, 4);
});

for (const [description, body, status = 502] of [
  ['a 201 with complete delivery fields', delivered, 201],
  ['a 503 with complete delivery fields', delivered, 503],
  ['a 200 without webhook counts', {success: true, results: []}, 200],
  ['a 502 with success false and matching webhook counts', {...delivered, success: false, webhookResults: {sent: 0, total: 0}}],
  ['a 502 with mixed recipient results', {...delivered, results: [{success: true}, {success: false}]}],
  ['a 502 with incomplete webhooks', {...delivered, webhookResults: {sent: 0, total: 1}}],
  ['a 502 with malformed webhook counts', {...delivered, webhookResults: {sent: '1', total: '1'}}],
  ['a 502 with a malformed recipient result', {...delivered, results: [null]}],
  ['a 502 with only an overall success flag', {success: true}],
  ['a 502 with an unrecognized message', {message: 'Unknown response'}],
  ['a 502 claiming no updates', noUpdates],
  ['an unrecognized 200', {}, 200]
]) {
  test(`${description} keeps versions pending and fails the run`, async t => {
    const response = Response.json({...body, ...incompleteAlerts}, {status});
    const {run, rows, pendingRows} = notificationRun(t, response);
    await assert.rejects(run, error => error.message.startsWith(`Notification delivery failed (${status}); pending updates retained for retry`));
    assert.deepEqual(pendingRows.map(row => row.notification_sent_at), [null, null]);
    assert.equal(rows.length, 4);
  });
}

test('a generic JSON 502 keeps versions pending and fails the run', async t => {
  const response = Response.json({error: 'Bad Gateway'}, {status: 502});
  const {run, rows, pendingRows} = notificationRun(t, response);
  await assert.rejects(run, /Notification delivery failed \(502\); pending updates retained for retry/);
  assert.deepEqual(pendingRows.map(row => row.notification_sent_at), [null, null]);
  assert.equal(rows.length, 4);
});

test('a non-JSON 502 keeps versions pending and fails the run', async t => {
  const response = new Response('<h1>Bad Gateway</h1>', {status: 502, headers: {'Content-Type': 'text/html'}});
  const {run, rows, pendingRows} = notificationRun(t, response);
  await assert.rejects(run, /Notification delivery failed \(502\); pending updates retained for retry/);
  assert.deepEqual(pendingRows.map(row => row.notification_sent_at), [null, null]);
  assert.equal(rows.length, 4);
});

const retired = {
  success: false, digestComplete: true, permanentFailures: 2,
  results: [{success: true}, {success: false, permanent: true}],
  webhookResults: {sent: 1, rejected: 1, total: 2}
};

test('a completed digest with permanent rejections retires pending versions and reports failure', async t => {
  const {run, pendingRows} = notificationRun(t, Response.json(retired, {status: 207}));
  await assert.rejects(run, /digest retired with 2 permanent rejection/);
  assert.ok(pendingRows.every(row => row.notification_sent_at));
});

for (const partial of [{digestComplete:false}, {permanentFailures:1}, {results:[{success:false}]},
    {webhookResults:{sent:1,rejected:1,total:3}}]) {
  test(`an inconsistent 207 keeps the digest pending: ${JSON.stringify(partial)}`, async t => {
    const {run, pendingRows} = notificationRun(t, Response.json({...retired, ...partial}, {status:207}));
    await assert.rejects(run, /pending updates retained/);
    assert.ok(pendingRows.every(row => row.notification_sent_at === null));
  });
}
