(function () {
  'use strict';
  var showPassword = document.querySelector('[data-show-password]');
  var loginPassword = document.getElementById('login-password');
  if (showPassword && loginPassword) {
    function updatePasswordVisibility() {
      loginPassword.type = showPassword.checked ? 'text' : 'password';
    }
    showPassword.addEventListener('change', updatePasswordVisibility);
    updatePasswordVisibility();
  }
  document.querySelectorAll('.tablecard').forEach(function(card) {
    var table=card.querySelector('table'), search=card.querySelector('[data-search]'), count=card.querySelector('[data-count]');
    if(!table) return;
    var filters=Array.from(card.querySelectorAll('[data-filter-col]')); function filter(){var q=search?search.value.toLowerCase().trim():'',visible=0;Array.from(table.tBodies[0].rows).forEach(function(row){row.hidden=row.textContent.toLowerCase().indexOf(q)<0||filters.some(function(f){return f.value&&row.cells[Number(f.dataset.filterCol)].textContent.trim()!==f.value;});if(!row.hidden)visible++;});if(count)count.textContent=visible+' records';}if(search)search.addEventListener('input',filter);filters.forEach(function(f){f.addEventListener('change',filter);});
    table.querySelectorAll('[data-sort]').forEach(function(button,index){var asc=true;button.addEventListener('click',function(){var rows=Array.from(table.tBodies[0].rows);rows.sort(function(a,b){return (asc?1:-1)*a.cells[index].textContent.trim().localeCompare(b.cells[index].textContent.trim(),undefined,{numeric:true,sensitivity:'base'});});rows.forEach(function(row){table.tBodies[0].appendChild(row);});asc=!asc;});});
  });
  document.querySelectorAll('button[data-confirm]').forEach(function(button){button.addEventListener('click',function(e){if(!window.confirm(button.dataset.confirm))e.preventDefault();});});
  document.querySelectorAll('[data-cost-table]').forEach(function(table){function update(){var total=0;Array.from(table.tBodies[0].rows).forEach(function(row){total+=Number(row.querySelector('[data-qty]').dataset.qty)*(Number(row.querySelector('input').value)||0);});var output=document.querySelector('[data-total]');if(output)output.textContent=total.toLocaleString('en-PH',{minimumFractionDigits:2,maximumFractionDigits:2});}table.addEventListener('input',update);update();});
}());
