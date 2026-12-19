// Two real tabs change model/effort in an owned clone, then restore the choice.
// 5 checks. No agent turn starts and no new provider login is attempted.
async page=>{
  const origin=await page.evaluate(()=>location.origin),results=[],route=origin+'/p/j1p2_cold_desktop'
  const check=(name,ok)=>results.push({name,ok:!!ok})
  const open=async p=>{await p.goto(route);await p.waitForSelector('.phx-connected #agent-choice');await p.locator('#agent-choice').click();await p.waitForSelector('#agent-settings-sheet #agent-model')}
  await open(page)
  const model=page.locator('#agent-model'),old=await model.inputValue()
  const selected=page.locator('#agent-effort [aria-pressed=true]')
  const oldEffort=await selected.count()?await selected.getAttribute('phx-value-effort'):''
  const values=await model.locator('option').evaluateAll(options=>options.map(o=>o.value).filter(Boolean))
  const choice=values.find(v=>v!==old)
  if(!choice)throw new Error('Need a second supported model in this configured lane')
  const other=await page.context().newPage()
  try{
    await open(other)
    await model.selectOption(choice)
    await other.waitForFunction(choice=>document.getElementById('agent-model').value===choice,choice)
    check('a model choice refreshes the second real tab',await other.locator('#agent-model').inputValue()===choice)
    await page.locator('#agent-effort-low').click()
    await other.waitForSelector('#agent-effort-low[aria-pressed=true]')
    check('effort refreshes the second real tab',await other.locator('#agent-effort-low').getAttribute('aria-pressed')==='true')
    await open(page)
    check('model and effort survive a routed reload',await model.inputValue()===choice&&await page.locator('#agent-effort-low').getAttribute('aria-pressed')==='true')
    check('model form avoids automatic recovery and starts no turn',await page.locator('#agent-model-form').getAttribute('phx-auto-recover')==='ignore'&&await page.locator('#composer-stop').count()===0&&await other.locator('#composer-stop').count()===0)
    await model.selectOption(old)
    if(oldEffort)await page.locator('#agent-effort-'+oldEffort).click()
    await other.waitForFunction(old=>document.getElementById('agent-model').value===old,old)
    check('restoring the choices restores both tabs',await model.inputValue()===old&&await other.locator('#agent-model').inputValue()===old)
  }finally{await other.close()}
  return results
}
