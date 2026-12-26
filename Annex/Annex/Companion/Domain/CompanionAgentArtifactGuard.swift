import Foundation

nonisolated extension CompanionAgentArtifactPolicy {
    /// Page-world hardening runs at document start in every frame. No host, pairing, asset ID or file URL
    /// is interpolated. The only injected value is a fresh per-load nonce, captured by the bound functions.
    var guardScript: String {
        #"""
        (() => {
          'use strict';
          const define = Object.defineProperty, freeze = Object.freeze;
          const lock = (object, name, value) => {
            if (!object) return;
            const property = Object.getOwnPropertyDescriptor(object, name);
            if (!property || property.configurable || property.writable) {
              define(object, name, {value, writable:false, configurable:false});
            }
          };
          const deny = (object, names) => {
            for (const name of names.split(' ')) lock(object, name, undefined);
          };
          for (const name of Object.getOwnPropertyNames(window)) {
            if (/^(RTC|webkitRTC|mozRTC)/.test(name)) lock(window, name, undefined);
          }
          for (const api of [window.StorageManager, window.MediaDevices, window.Storage, window.IDBFactory]) {
            if (!api) continue;
            for (const name of Object.getOwnPropertyNames(api.prototype)) {
              if (name !== 'constructor') lock(api.prototype, name, undefined);
            }
          }
          for (const object of [Window.prototype, window]) {
            deny(object, 'WebSocket WebTransport EventSource RTCPeerConnection webkitRTCPeerConnection mozRTCPeerConnection RTCDataChannel Worker SharedWorker BroadcastChannel ShadowRealm localStorage sessionStorage indexedDB webkitIndexedDB caches cookieStore openDatabase open showOpenFilePicker showSaveFilePicker showDirectoryPicker');
          }
          for (const object of [Navigator.prototype, navigator]) {
            deny(object, 'sendBeacon getUserMedia webkitGetUserMedia mozGetUserMedia getDisplayMedia mediaDevices registerProtocolHandler serviceWorker storage locks geolocation clipboard share canShare credentials');
          }
          for (const object of [Document.prototype, HTMLDocument.prototype, document]) {
            deny(object, 'cookie requestStorageAccess requestStorageAccessFor hasStorageAccess');
          }
          if (window !== window.top) return;
          const handler = window.webkit.messageHandlers.worksheet;
          const post = handler.postMessage.bind(handler);
          const stringify = JSON.stringify, parse = JSON.parse, isInteger = Number.isInteger;
          const size = new TextEncoder(), bytes = size.encode.bind(size);
          const prefix = '{"nonce":"\#(nonce)","operation":';
          const check = condition => { if (!condition) throw new TypeError('Invalid worksheet operation'); };
          const keyOK = (k, empty=false) => typeof k === 'string' && (empty || k.length) && bytes(k).length <= 256;
          const send = async operation => {
            // JSON.stringify invokes inherited toJSON hooks. Only serialize guest data,
            // then append it to the fixed ASCII envelope on the way into the bound handler.
            const encoded = stringify(operation);
            check(typeof encoded === 'string' && prefix.length + bytes(encoded).length + 1 <= 524288);
            return parse(await post(prefix + encoded + '}'));
          };
          const subscribers = new Set();
          const data = freeze({
            async get(key) { check(keyOK(key)); return send({__proto__:null,op:'get',key}); },
            async set(key,value) {
              check(keyOK(key));
              const encoded = stringify(value, (_,item) => {
                check(item !== undefined && typeof item !== 'function' && typeof item !== 'symbol'
                      && (typeof item !== 'number' || Number.isFinite(item)));
                return item;
              });
              check(bytes(encoded).length <= 262144);
              const plain = parse(encoded);
              const depth = (v,d) => {
                if (v !== null && typeof v === 'object') {
                  check(d < 32);
                  for (const child of Object.values(v)) depth(child,d+1);
                }
              };
              depth(plain,0);
              return send({__proto__:null,op:'set',key,value:plain});
            },
            async delete(key) { check(keyOK(key)); return send({__proto__:null,op:'delete',key}); },
            async list(prefix='',cursor='',limit=128) {
              check(keyOK(prefix,true) && keyOK(cursor,true) && isInteger(limit) && limit >= 1 && limit <= 128);
              return send({__proto__:null,op:'list',prefix,cursor,limit});
            },
            subscribe(callback) {
              check(typeof callback === 'function');
              subscribers.add(callback);
              return () => subscribers.delete(callback);
            }
          });
          lock(window, 'clubhouse', freeze({data}));
          lock(window, '__clubhouseReset', revision => {
            for (const callback of [...subscribers]) {
              try { callback(freeze({revision,reset:true})); } catch {}
            }
          });
        })();
        """#
    }

    /// The client world has its own DOM wrappers and prototypes. The page cannot replace
    /// closest/href, intercept serialization, or post directly to this handler.
    var navigationScript: String {
        #"""
        (() => {
          'use strict';
          const handler = window.webkit.messageHandlers.artifactNavigation;
          const post = handler.postMessage.bind(handler);
          const prefix = '{"nonce":"\#(nonce)",';
          document.addEventListener('securitypolicyviolation', event => {
            if (event.isTrusted && /^https?:/i.test(event.blockedURI)) post(prefix + '"remote":true}').catch(()=>{});
          });
          document.addEventListener('click', event => {
            if (!event.isTrusted || event.defaultPrevented || !(event.target instanceof Element)) return;
            const anchor = event.target.closest('a[href]');
            if (!(anchor instanceof HTMLAnchorElement)) return;
            const href = anchor.href;
            if (!/^https:\/\//i.test(href)) return;
            event.preventDefault();
            post(prefix + '"link":' + JSON.stringify(href) + '}').catch(()=>{});
          },true);
        })();
        """#
    }
}
