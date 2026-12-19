// Production Guide with three primitive parts and two ordinary glue joints in a clone.
// 6 checks. It establishes playback and exported bytes, not physical assembly.
async page => {
  const root=await page.evaluate(()=>location.origin),results=[]
  const check=(name,ok,detail={})=>results.push({name,ok:!!ok,...detail})
  await page.goto(root+'/p/j1p2_guide_simple?tab=assemble')
  await page.waitForSelector('.phx-connected #guide-player')
  check('generated guide opens its first of three steps',(await page.locator('.guide-counter').textContent()).trim()==='1 of 3'&&await page.locator('#guide-prev').isDisabled())
  await page.locator('#guide-next').click()
  await page.waitForFunction(()=>document.querySelector('.guide-counter')?.textContent.trim()==='2 of 3')
  const second=await page.locator('#guide-title').textContent()
  await page.locator('#guide-replay').click()
  check('Replay retains the selected step',await page.locator('#guide-title').textContent()===second)
  await page.locator('#guide-next').click()
  await page.waitForFunction(()=>document.querySelector('.guide-counter')?.textContent.trim()==='3 of 3')
  check('Next reaches the last step and stops',await page.locator('#guide-next').isDisabled())
  await page.locator('#guide-prev').click()
  await page.waitForFunction(()=>document.querySelector('.guide-counter')?.textContent.trim()==='2 of 3')
  check('Previous restores the same step',await page.locator('#guide-title').textContent()===second)
  const files=[]
  for(const id of ['guide-pdf-download','guide-html-download']){
    const href=await page.locator('#'+id).getAttribute('href'),response=await page.request.get(root+href)
    const body=await response.body();files.push({id,href,status:response.status(),bytes:body.length,signature:body.toString().slice(0,20)})
  }
  check('exported guide serves PDF and HTML',files.every(f=>f.status===200&&f.bytes>100)&&files[0].signature.startsWith('%PDF'),{files})
  check('all generated step pictures have owned file links',await page.locator('#guide-picture-downloads a[download][href]').count()===4)
  return results
}
