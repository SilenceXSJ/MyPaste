//! Narrow synchronous ABI. An opaque store belongs to the Mac client's serial
//! worker. Every request gets an independently owned reply, including failures.
use crate::{model::*, store::Store};
use anyhow::{Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    ffi::{CStr, CString, c_char, c_void},
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
    ptr, slice,
};

#[repr(C)]
#[derive(Copy, Clone)]
pub struct Bytes {
    data: *const c_void,
    len: usize,
}

pub struct Reply {
    json: CString,
    buffers: Vec<Vec<u8>>,
}

impl Reply {
    fn boxed(value: Value, buffers: Vec<Vec<u8>>) -> *mut Self {
        // serde_json escapes all NULs inside strings.
        Box::into_raw(Box::new(Self {
            json: CString::new(value.to_string()).unwrap(),
            buffers,
        }))
    }
    fn error(msg: &str) -> *mut Self {
        Self::boxed(json!({"error":msg}), vec![])
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Request {
    Settings,
    Configure {
        settings: Settings,
    },
    Check {
        source: Source,
        front: String,
        types: Vec<Vec<String>>,
    },
    Capture {
        types: Vec<Vec<String>>,
        source: Source,
        front: String,
        time: i64,
    },
    New {
        types: Vec<Vec<String>>,
        board: Option<Id>,
    },
    Edit {
        id: Id,
        types: Vec<Vec<String>>,
    },
    Rename {
        id: Id,
        title: String,
    },
    Get {
        ids: Vec<Id>,
        plain: bool,
    },
    Image {
        id: Id,
    },
    Promote {
        ids: Vec<Id>,
    },
    List {
        query: Query,
        offset: usize,
    },
    Boards,
    Sources,
    Cards {
        ids: Vec<Id>,
    },
    Reorder {
        ids: Vec<Id>,
        board: Option<Id>,
        before: Option<Id>,
    },
    SetBoard {
        id: Option<Id>,
        name: String,
        color: u32,
    },
    RemoveBoard {
        id: Id,
    },
    Pin {
        ids: Vec<Id>,
        board: Option<Id>,
    },
    Delete {
        ids: Vec<Id>,
    },
    Restore,
    Clear,
    Clean,
}

fn allowed(cfg: &Settings, source: &Source, front: &str, types: &[String]) -> bool {
    !cfg.paused(now())
        && !cfg.ignores(&source.bundle)
        && !cfg.ignores(front)
        && source.bundle != Source::local().bundle
        && !types.iter().any(|s| skip_flavor(s))
}

fn unpack(types: Vec<Vec<String>>, raw: &[Bytes]) -> Result<Payload> {
    ensure!(
        types.len() <= MAX_ITEMS && types.iter().map(Vec::len).sum::<usize>() == raw.len(),
        "格式数量异常"
    );
    let mut remaining = MAX_BYTES;
    let mut iter = raw.iter();
    let mut items = Vec::new();
    for names in types {
        let mut item = Part::new();
        for name in names {
            let blob = iter.next().unwrap();
            ensure!(!blob.data.is_null() && blob.len > 0, "空的剪贴板数据");
            ensure!(blob.len <= remaining, "单次复制超过 64 MB");
            remaining -= blob.len;
            // SAFETY: The caller keeps each buffer alive for all of mp_call.
            let data = unsafe { slice::from_raw_parts(blob.data.cast::<u8>(), blob.len) };
            ensure!(!item.contains_key(&name), "单个项目的格式重复");
            item.insert(name, data.to_vec());
        }
        items.push(item);
    }
    let payload = Payload(items);
    payload.validate()?;
    Ok(payload)
}

fn execute(store: &mut Store, req: Request, raw: &[Bytes]) -> Result<(Value, Vec<Vec<u8>>)> {
    let mut buffers = vec![];
    let mut result = json!({});
    match req {
        Request::Settings => result = json!({"settings":store.settings()?}),
        Request::Configure { mut settings } => {
            settings.height = settings.height.clamp(164., 480.);
            ensure!(
                [1, 7, 30, 90, 365, 0].contains(&settings.days),
                "无效的保留时间"
            );
            store.save_settings(&settings)?;
        }
        Request::Check {
            source,
            front,
            types,
        } => {
            result = json!({"allowed":allowed(&store.settings()?,&source,&front,&types.concat())});
        }
        Request::Capture {
            types,
            source,
            front,
            time,
        } => {
            let cfg = store.settings()?;
            let names = types.iter().flatten().cloned().collect::<Vec<_>>();
            if allowed(&cfg, &source, &front, &names) && !cfg.paused(time) {
                let payload = unpack(types, raw)?;
                let id = store.capture(&payload, &source, time)?;
                result = json!({"id":id});
            }
        }
        Request::New { types, board } => {
            let id = store.create(&unpack(types, raw)?, board, now())?;
            result = json!({"id":id});
        }
        Request::Edit { id, types } => store.edit(id, &unpack(types, raw)?)?,
        Request::Rename { id, title } => store.rename(id, &title)?,
        Request::Get { ids, plain } => {
            let mut names = Vec::new();
            for part in store.compose(&ids, plain)?.0 {
                let mut types = vec![];
                for (ty, value) in part {
                    types.push(ty);
                    buffers.push(value);
                }
                names.push(types);
            }
            result = json!({"types":names});
        }
        Request::Image { id } => {
            let payload = store.payload(id)?;
            let Some(bytes) = payload.into_image() else {
                bail!("没有图片数据")
            };
            buffers.push(bytes);
            result = json!({"types":[["image"]]});
        }
        Request::Promote { ids } => store.promote(&ids, now())?,
        Request::List { query, offset } => {
            let ids = store.find(&query)?;
            let cards = ids
                .iter()
                .skip(offset)
                .take(PAGE)
                .map(|&id| store.card(id))
                .collect::<Result<Vec<_>>>()?;
            // Avoid converting thousands of IDs to decimal strings and back.
            // Both ends of this process-local ABI use native-endian Int64.
            result = json!({"cards":cards,"count":ids.len()});
            buffers.push(ids.into_iter().flat_map(Id::to_ne_bytes).collect());
        }
        Request::Boards => result = json!({"boards":store.boards()?}),
        Request::Sources => result = json!({"sources":store.sources()?}),
        Request::Cards { ids } => {
            ensure!(ids.len() <= MAX_ITEMS, "单页过大");
            let cards = ids
                .into_iter()
                .map(|id| store.card(id))
                .collect::<Result<Vec<_>>>()?;
            result = json!({"cards":cards});
        }
        Request::Reorder { ids, board, before } => store.reorder(&ids, board, before)?,
        Request::SetBoard { id, name, color } => {
            result = json!({"id":store.put_board(id,&name,color)?})
        }
        Request::RemoveBoard { id } => store.remove_board(id)?,
        Request::Pin { ids, board } => store.pin(&ids, board)?,
        Request::Delete { ids } => result = json!({"allowed":store.delete(&ids)?}),
        Request::Restore => store.restore()?,
        Request::Clear => {
            store.expire(i64::MAX)?;
        }
        Request::Clean => {
            store.clean(store.settings()?.days, now())?;
        }
    }
    Ok((result, buffers))
}

// SAFETY contract for all symbols is defined in bridge/MyPaste.h. No Swift
// buffer or request pointer is stored in a reply, nor in the database handle.
// AppKit invalidates a drag pasteboard at the end of the callback. Use a
// snapshot of preferences to check its metadata before asking for any data.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mp_drop_allowed(json: *const c_char) -> bool {
    #[derive(Deserialize)]
    struct DropCheck {
        settings: Settings,
        source: Source,
        front: String,
        types: Vec<Vec<String>>,
    }
    if json.is_null() {
        return false;
    }
    catch_unwind(|| {
        let bytes = unsafe { CStr::from_ptr(json) }.to_bytes();
        serde_json::from_slice::<DropCheck>(bytes).is_ok_and(|check| {
            allowed(
                &check.settings,
                &check.source,
                &check.front,
                &check.types.concat(),
            )
        })
    })
    .unwrap_or(false)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mp_open(root: *const c_char, error: *mut *mut Reply) -> *mut Store {
    let result = catch_unwind(|| -> Result<Store> {
        if root.is_null() {
            Store::memory()
        } else {
            Store::open(Path::new(unsafe { CStr::from_ptr(root) }.to_str()?))
        }
    });
    let message = match result {
        Ok(Ok(store)) => return Box::into_raw(Box::new(store)),
        Ok(Err(e)) => format!("打不开历史库：{e}"),
        Err(_) => "历史库初始化异常".into(),
    };
    if !error.is_null() {
        unsafe { *error = Reply::error(&message) };
    }
    ptr::null_mut()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mp_call(
    store: *mut Store,
    req: *const c_char,
    parts: *const Bytes,
    count: usize,
) -> *mut Reply {
    let response = catch_unwind(AssertUnwindSafe(|| -> Result<_> {
        ensure!(!store.is_null() && !req.is_null(), "无效的历史库请求");
        ensure!(
            count <= MAX_ITEMS * 24 && (count == 0 || !parts.is_null()),
            "无效的数据片段"
        );
        let request = serde_json::from_slice(unsafe { CStr::from_ptr(req) }.to_bytes())?;
        let bytes = if count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(parts, count) }
        };
        execute(unsafe { &mut *store }, request, bytes)
    }));
    match response {
        Ok(Ok((object, buffers))) => Reply::boxed(object, buffers),
        Ok(Err(e)) => Reply::error(&e.to_string()),
        Err(_) => Reply::error("历史库处理异常"),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mp_json(reply: *const Reply) -> *const c_char {
    if reply.is_null() {
        return ptr::null();
    }
    unsafe { &*reply }.json.as_ptr()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mp_buffer(reply: *const Reply, index: usize) -> Bytes {
    if let Some(bytes) = unsafe { reply.as_ref() }.and_then(|r| r.buffers.get(index)) {
        Bytes {
            data: bytes.as_ptr().cast(),
            len: bytes.len(),
        }
    } else {
        Bytes {
            data: ptr::null(),
            len: 0,
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mp_free_reply(reply: *mut Reply) {
    if !reply.is_null() {
        drop(unsafe { Box::from_raw(reply) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mp_close(store: *mut Store) {
    if !store.is_null() {
        drop(unsafe { Box::from_raw(store) });
    }
}
