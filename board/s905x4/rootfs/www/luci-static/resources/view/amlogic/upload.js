'use strict';
'require view';
'require rpc';
'require ui';
'require dom';
'require poll';
'require fs';
'require request';
'require view.amlogic.shared as amlogicShared';

const callUploadPath = rpc.declare({
	object: 'luci.amlogic',
	method: 'upload_path',
	expect: { path: '/tmp/upload/' }
});
const callList = rpc.declare({ object: 'luci.amlogic', method: 'list_uploads' });
const callDelete = rpc.declare({ object: 'luci.amlogic', method: 'delete_upload', params: ['name'] });
const callInstall = rpc.declare({ object: 'luci.amlogic', method: 'install_upload', params: ['name'] });
const callStartUpd = rpc.declare({ object: 'luci.amlogic', method: 'start_update', params: ['amlogic_update_sel'] });
const callStartKnl = rpc.declare({ object: 'luci.amlogic', method: 'start_kernel' });
const callLogTail = rpc.declare({ object: 'luci.amlogic', method: 'read_log_tail', params: ['name'], expect: { line: '' } });
const callState = rpc.declare({ object: 'luci.amlogic', method: 'state' });

return view.extend({
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	load: function() {
		amlogicShared.ensureCss();
		return callUploadPath();
	},

	render: function(path) {
		const view = this;
		const tableContainer = E('div');
		const descSpan = E('span', { class: 'amlogic-status-ok', style: 'font-weight:bold' });

		const fwBtn = E('input', {
			type: 'button',
			class: 'cbi-button cbi-button-reload',
			value: _('Update OpenWrt firmware'),
			style: 'display:none',
			click: ui.createHandlerFn(this, function(ev) {
				return doButton(ev.currentTarget, _('Updating...'), _('Update Failed'), function() {
					return callStartUpd('auto@updated@/tmp');
				});
			})
		});
		const knBtn = E('input', {
			type: 'button',
			class: 'cbi-button cbi-button-reload',
			value: _('Replace OpenWrt Kernel'),
			style: 'display:none; margin-left:5px',
			click: ui.createHandlerFn(this, function(ev) {
				return doButton(ev.currentTarget, _('Updating...'), _('Update Failed'), function() {
					return callStartKnl();
				});
			})
		});

		const fwLog = E('span');
		const knLog = E('span');
		const fwVer = E('span', _('Collecting data...'));

		function doButton(btn, busyText, fail, fn) {
			btn.disabled = true;
			btn.value = busyText;
			return Promise.resolve(fn()).then(function(r) {
				if (!r || r.code !== 0) {
					btn.value = fail;
					btn.disabled = false;
				}
			}).catch(function() {
				btn.value = fail;
				btn.disabled = false;
			});
		}

		function refreshList() {
			return callList().then(function(info) {
				dom.content(tableContainer, buildTable(info.items || [], info.path));
				let parts = [];
				if (info.has_config)
					parts.push(_('There are config file in the upload directory, and you can restore the config. '));
				if (info.has_kernel)
					parts.push(_('There are kernel files in the upload directory, and you can replace the kernel.'));
				if (info.has_firmware)
					parts.push(_('There are openwrt firmware file in the upload directory, and you can update the openwrt.'));
				descSpan.textContent = parts.length ? ' Tip: ' + parts.join('') : '';
				fwBtn.style.display = info.has_firmware ? '' : 'none';
				knBtn.style.display = info.has_kernel ? '' : 'none';
			});
		}

		function buildTable(items, dir) {
			const tbl = E('table', { class: 'table cbi-section-table' }, [
				E('tr', { class: 'tr cbi-section-table-titles' }, [
					E('th', { class: 'th' }, _('File name')),
					E('th', { class: 'th' }, _('Modify time')),
					E('th', { class: 'th' }, _('Attributes')),
					E('th', { class: 'th' }, _('Size')),
					E('th', { class: 'th' }, _('Remove')),
					E('th', { class: 'th' }, _('Install'))
				])
			]);

			items.forEach(function(it) {
				const removeBtn = E('input', {
					type: 'button',
					class: 'cbi-button cbi-button-remove',
					value: _('Remove'),
					click: ui.createHandlerFn(view, function(ev) {
						return callDelete(it.name).then(refreshList);
					})
				});

				let installCell;
				if (it.ipk) {
					installCell = E('input', {
						type: 'button',
						class: 'cbi-button cbi-button-apply',
						value: _('Install'),
						click: ui.createHandlerFn(view, function(ev) {
							ev.currentTarget.disabled = true;
							return callInstall(it.name).then(function(r) {
								if (r && r.code !== 0 && r.output)
									ui.addNotification(null, E('p', { class: 'amlogic-status-err' }, [
										r.output,
										E('br'),
										E('b', _('Please refresh the page to see the changes.'))
									]));
								else if (r && r.code === 0)
									ui.addNotification(null, E('p', { class: 'amlogic-status-ok' },
										_('Package installed successfully. Please refresh the page to see the changes.')));
								return refreshList();
							});
						})
					});
				}
				else if (it.cfg) {
					installCell = E('input', {
						type: 'button',
						class: 'cbi-button cbi-button-apply',
						value: _('Restore'),
						click: ui.createHandlerFn(view, function(ev) {
							ev.currentTarget.disabled = true;
							ui.addNotification(null, E('p', { class: 'amlogic-status-ok' },
								_('Tip: The config is being restored, and it will automatically restart after completion.')));
							return callInstall(it.name);
						})
					});
				}
				else {
					installCell = E('span', '-');
				}

				tbl.appendChild(E('tr', { class: 'tr cbi-rowstyle-1' }, [
					E('td', { class: 'td' }, it.name),
					E('td', { class: 'td' }, it.mtime),
					E('td', { class: 'td' }, it.modestr),
					E('td', { class: 'td' }, it.size),
					E('td', { class: 'td' }, removeBtn),
					E('td', { class: 'td' }, installCell)
				]));
			});

			if (!items.length)
				tbl.appendChild(E('tr', [E('td', { class: 'td', colspan: '6' }, _('No specify upload file.'))]));

			return tbl;
		}

		const uploadStatus = E('span');
		const uploadFileName = E('span', { style: 'margin-right:1em' });

		function uploadFile(file, target, basename) {
			const data = new FormData();
			data.append('sessionid', rpc.getSessionID());
			data.append('filename', target);
			data.append('filedata', file);

			uploadStatus.textContent = _('Uploading file…') + ' 0%';

			return request.post(L.env.cgi_base + '/cgi-upload', data, {
				timeout: 0,
				progress: function(ev) {
					if (ev && ev.total) {
						const pct = Math.min(100, (ev.loaded / ev.total) * 100);
						uploadStatus.textContent = _('Uploading file…') + ' ' + pct.toFixed(1) + '%';
					}
				}
			}).then(function(res) {
				const reply = res.json();
				if (reply && reply.failure)
					throw new Error(reply.message || _('Create upload file error.'));
				uploadStatus.textContent = _('File saved to') + ' ' + target;
				return refreshList();
			});
		}

		const hiddenFileInput = E('input', {
			type: 'file',
			style: 'display:none',
			change: ui.createHandlerFn(this, function(ev) {
				const file = ev.target.files && ev.target.files[0];
				if (!file)
					return;
				const basename = file.name.replace(/^.*[\\\/]/, '');
				const target = path.replace(/\/+$/, '') + '/' + basename;
				uploadFileName.textContent = basename;
				uploadStatus.textContent = _('Uploading file…') + ' 0%';
				return uploadFile(file, target, basename).catch(function(e) {
					uploadStatus.textContent = _('Create upload file error.') + ' ' + (e && e.message ? e.message : e);
				}).finally(function() {
					hiddenFileInput.value = '';
				});
			})
		});

		const uploadBtn = E('input', {
			type: 'button',
			class: 'cbi-button cbi-button-apply',
			value: _('Upload file...'),
			click: function() {
				hiddenFileInput.click();
			}
		});

		poll.add(function() {
			return Promise.all([
				callLogTail('firmware').then(function(l) {
					dom.content(fwLog, l && l !== '\n' ? E('span', { class: 'amlogic-status-info' }, ' ' + l) : '');
				}),
				callLogTail('kernel').then(function(l) {
					dom.content(knLog, l && l !== '\n' ? E('span', { class: 'amlogic-status-info' }, ' ' + l) : '');
				})
			]);
		}, 1);

		callState().then(function(s) {
			dom.content(fwVer, s.current_firmware_version
				? E('span', { class: 'amlogic-status-ok' }, _('Current Version') + ' [ ' + s.current_firmware_version + ' ] ')
				: E('span', { class: 'amlogic-status-err' }, _('Invalid value.')));
		});

		refreshList();

		return E('div', {}, [
			E('h2', _('Upload')),
			E('p', _('Update plugins first, then update the kernel or firmware.')),
			E('p', _('After uploading [Firmware], [Kernel], [IPK] or [Backup Config], the operation buttons will be displayed.')),
			E('div', { class: 'cbi-section' }, [
				E('label', { style: 'display:inline-block;width:150px' }, _('Choose local file:')),
				uploadBtn,
				' ',
				uploadFileName,
				hiddenFileInput,
				E('br'),
				uploadStatus
			]),
			E('h3', _('Upload file list')),
			E('div', { class: 'cbi-section' }, [descSpan, tableContainer]),
			E('div', { class: 'cbi-section' }, [
				E('p', { style: 'text-align:center' }, _('After uploading firmware (.img/.img.gz/.img.xz/.7z suffix) or kernel files (3 kernel files), the update button will be displayed.')),
				E('div', { style: 'text-align:center' }, [fwBtn, knBtn, ' ', fwVer, '　', fwLog, knLog])
			])
		]);
	}
});
