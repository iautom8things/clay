// Save, explicit Restore confirmation and Undo using real retained revisions.
// 5 checks. Uses the owned j1p2_edit_<profile> clone and leaves its last edit restored.
async page=>{
  const origin=await page.evaluate(()=>location.origin),device=page.viewportSize().width<600?'phone':'desktop',route=`${origin}/p/j1p2_edit_${device}`,results=[]
  const check=(name,ok,detail={})=>results.push({name,ok:!!ok,...detail})
  await page.goto(route+'?sheet=history')
  await page.waitForSelector('.phx-connected #history-list')
  const id=await page.locator('#viewer').getAttribute('data-project'),file=`${origin}/files/${id}/.clay/scene.json`
  const read=async()=>await(await page.request.get(file)).text()
  const save=async label=>{
    await page.locator('#history-sheet form input[name=label]').fill(label)
    await page.locator('#history-sheet form button[type=submit]').click()
    await page.waitForFunction(()=>/Saved as|Nothing changed/.test(document.querySelector('#toast .k-toast-text')?.textContent||''))
    return Number((await page.locator('#history-list > li').first().getAttribute('id')).replace('revision-',''))
  }
  const before=await save('J1 before the History walkthrough'),baseline=await read()
  await page.goto(route+'?tab=objects&sel=part')
  await page.waitForSelector('.phx-connected #dim-x-part')
  const input=page.locator('#dim-x-part'),old=await input.inputValue(),next=old==='28'?'29':'28'
  await input.fill(next);await input.press('Tab')
  await page.waitForFunction(async({file,next})=>{const scene=await(await fetch(file,{cache:'no-store'})).json();return scene.objects.find(o=>o.id==='part').source.size[0]===Number(next)},{file,next})
  await page.waitForFunction(next=>{const v=window.liveSocket.main.getHook(document.getElementById('viewer')).viewer;return !v.state.loading&&v.objects.get('part')?.row.bbox.size[0]===Number(next)},next)
  const changed=await read()
  await page.goto(route+'?sheet=history')
  await page.waitForSelector('.phx-connected #history-list')
  const after=await save('J1 after the History walkthrough')
  check('Save creates a real changed revision',after>before&&changed!==baseline,{before,after})
  await page.locator(`#revision-${before} [phx-click=history_pick]`).click()
  await page.waitForSelector('#history-restore')
  await page.locator('#history-restore').click()
  await page.waitForSelector('#history-confirm')
  check('Restore asks for confirmation',await page.locator('#history-confirm').isVisible())
  await page.locator('#history-restore-confirm').click()
  await page.waitForFunction(()=>document.getElementById('toast-undo')?.textContent.trim()==='Undo',null,{timeout:90000})
  check('Restore returns the saved scene bytes',await read()===baseline)
  await page.screenshot({path:`/tmp/clay-print-flow/${device}-history-restored.png`})
  await page.locator('#toast-undo').click()
  await page.waitForFunction(()=>document.getElementById('toast-undo')?.textContent.trim()==='Redo',null,{timeout:90000})
  check('Undo returns the exact state replaced by Restore',await read()===changed)
  await page.screenshot({path:`/tmp/clay-print-flow/${device}-history-undone.png`})
  await page.reload();await page.waitForSelector('.phx-connected #viewer')
  check('the state restored by Undo survives reload',await read()===changed)
  return results
}
