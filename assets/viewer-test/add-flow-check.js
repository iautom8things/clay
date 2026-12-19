// Real Add Shape and library search in an owned clone, followed by exact removal.
// 5 checks. Agent-created hardware and destructive reset are outside this walkthrough.
async page=>{
  const origin=await page.evaluate(()=>location.origin),device=page.viewportSize().width<600?'phone':'desktop',results=[]
  const check=(name,ok,detail={})=>results.push({name,ok:!!ok,...detail})
  const route=origin+'/p/j1p2_edit_'+device
  await page.goto(route+'?tab=objects&sel=j1_added_fixture')
  await page.waitForSelector('.phx-connected #viewer')
  if(await page.locator('#delete-j1_added_fixture').count()){
    await page.getByRole('button',{name:'Actions for J1 added fixture',exact:true}).click()
    await page.locator('#delete-j1_added_fixture').click()
    await page.waitForFunction(()=>!document.querySelector('#panel-j1_added_fixture'))
  }
  await page.goto(route+'?sheet=add')
  await page.waitForSelector('.phx-connected #add-panel')
  const id=await page.locator('#viewer').getAttribute('data-project'),file=origin+'/files/'+id+'/.clay/scene.json'
  const read=async()=>(await page.request.get(file)).text(),baseline=await read()
  const missingQuery=await page.evaluate(()=>crypto.randomUUID())
  await page.locator('#library-q').fill(missingQuery)
  await page.waitForSelector('#library-empty')
  check('library search exposes its empty result',await page.locator('#library-empty').isVisible())
  await page.locator('#library-q').fill('')
  await page.locator('[id^=library-][phx-click=library_pick]').first().waitFor()
  check('clearing search restores real library entries',await page.locator('[id^=library-][phx-click=library_pick]').count()>0)
  await page.locator('#add-mode-shape').click()
  await page.waitForSelector('#shape-form')
  await page.locator('#shape-form input[name=name]').fill('J1 added fixture')
  await page.locator('#shape-form input[name=x]').fill('13')
  await page.locator('#shape-form input[name=y]').fill('17')
  await page.locator('#shape-form input[name=z]').fill('19')
  await page.locator('#shape-form button[type=submit]').click()
  await page.waitForFunction(async file=>{const scene=await(await fetch(file,{cache:'no-store'})).json();return scene.objects.some(o=>o.name==='J1 added fixture')},file)
  const scene=JSON.parse(await read()),object=scene.objects.find(o=>o.name==='J1 added fixture')
  check('Add persists the exact primitive size',JSON.stringify(object.source.size)==='[13,17,19]',{id:object.id})
  await page.reload();await page.waitForSelector('.phx-connected #viewer')
  check('the added fixture survives reload',JSON.parse(await read()).objects.some(o=>o.id===object.id&&o.source.size[0]===13))
  await page.getByRole('button',{name:'Actions for J1 added fixture',exact:true}).click()
  await page.locator('#delete-'+object.id).click()
  await page.waitForFunction(async({file,id})=>{const scene=await(await fetch(file,{cache:'no-store'})).json();return !scene.objects.some(o=>o.id===id)},{file,id:object.id})
  check('Delete restores the previous scene with no agent turn',await read()===baseline&&await page.locator('#composer-stop').count()===0)
  return results
}
