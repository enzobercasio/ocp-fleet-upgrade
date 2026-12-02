import json, sys, base64
from http.server import BaseHTTPRequestHandler, HTTPServer
SCEN = sys.argv[1] if len(sys.argv) > 1 else "pre_pass"
R = {  # (group, version, plural): (kind, namespaced)
 ("", "v1", "secrets"): ("Secret", True), ("", "v1", "nodes"): ("Node", False),
 ("cluster.open-cluster-management.io","v1","managedclusters"):("ManagedCluster",False),
 ("cluster.open-cluster-management.io","v1beta1","clustercurators"):("ClusterCurator",True),
 ("config.openshift.io","v1","clusterversions"):("ClusterVersion",False),
 ("config.openshift.io","v1","clusteroperators"):("ClusterOperator",False),
 ("machineconfiguration.openshift.io","v1","machineconfigpools"):("MachineConfigPool",False),
 ("policy","v1","poddisruptionbudgets"):("PodDisruptionBudget",True),
 ("apiserver.openshift.io","v1","apirequestcounts"):("APIRequestCount",False),
}
b64 = lambda s: base64.b64encode(s.encode()).decode()
cond = lambda **kw: [{"type": k, "status": v} for k, v in kw.items()]
post = SCEN.startswith("post")
DATA = {
 "managedclusters": [{"metadata":{"name":"spoke-01"},"spec":{"managedClusterClientConfigs":[{"url":"http://127.0.0.1:8001"}]}}],
 "secrets": [{"metadata":{"name":"aap-upgrade-hooks","namespace":"spoke-01"},"data":{"token":b64("tok"),"ca.crt":b64("CA")}}],
 "clusterversions": [{"metadata":{"name":"version"},"spec":{"channel":"stable-4.20"},"status":{
     "desired":{"version":"4.21.5" if post else "4.20.8"},
     "history":([{"version":"4.21.5","state":"Completed"}] if post else [])+[{"version":"4.20.8","state":"Completed"}],
     "conditions":[{"type":"Upgradeable","status":"True"}],
     "availableUpdates":[{"version":"4.20.9"},{"version":"4.21.5"}] if not SCEN.endswith("conditional") else [],
     "conditionalUpdates":[{"release":{"version":"4.21.5"},"risks":[{"name":"SomeRisk"}]}] if SCEN.endswith("conditional") else None}}],
 "clusteroperators": [{"metadata":{"name":n},"status":{"conditions":cond(Available="True",Degraded="False",Progressing="False")}} for n in ["etcd","kube-apiserver","ingress"]]
     + ([{"metadata":{"name":"dns"},"status":{"conditions":cond(Available="True",Degraded="True",Progressing="False")}}] if SCEN=="pre_codegraded" else []),
 "nodes": [{"metadata":{"name":f"n{i}"},"spec":{},"status":{"conditions":cond(Ready="True")}} for i in range(3)],
 "machineconfigpools": [{"metadata":{"name":n},"spec":{"paused": post and SCEN=="post_eus" and n=="worker"},"status":{"machineCount":3,"updatedMachineCount":3,"conditions":cond(Updated="True",Degraded="False")}} for n in ["master","worker"]],
 "poddisruptionbudgets": ([{"metadata":{"name":"legacy-singleton","namespace":"demo-upgrade-blocker"},"status":{"expectedPods":1,"disruptionsAllowed":0}}] if SCEN=="pre_pdb" else [])
     + [{"metadata":{"name":"router","namespace":"openshift-ingress"},"status":{"expectedPods":2,"disruptionsAllowed":1}}],
 "apirequestcounts": [{"metadata":{"name":"flowschemas.v1beta3.flowcontrol.apiserver.k8s.io"},"status":{"removedInRelease":"1.32","requestCount":12}},
                      {"metadata":{"name":"pods.v1"},"status":{"requestCount":999}}],
 "clustercurators": [],
}
LOG = open("/tmp/fakeapi-requests.log","a")
class H(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def send(self, obj, code=200):
        b=json.dumps(obj).encode(); self.send_response(code)
        self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def resources(self, g, v):
        return {"kind":"APIResourceList","groupVersion":(f"{g}/{v}" if g else v),"resources":[
            {"name":p,"singularName":k.lower(),"namespaced":ns,"kind":k,"verbs":["get","list","patch","create","update","delete"]}
            for (gg,vv,p),(k,ns) in R.items() if gg==g and vv==v]}
    def route(self):
        LOG.write(f"REQ {self.command} {self.path} {self.headers.get("Accept")}\n"); LOG.flush()
        p=self.path.split("?")[0].rstrip("/").split("/")[1:]
        if p==["version"]: return self.send({"major":"1","minor":"34","gitVersion":"v1.34.0"})
        if p==["api"]: return self.send({"kind":"APIVersions","versions":["v1"]})
        if p==["apis"]:
            gm={}
            for g,v,_ in R:
                if g: gm.setdefault(g,set()).add(v)
            return self.send({"kind":"APIGroupList","groups":[{"name":g,"versions":[{"groupVersion":f"{g}/{v}","version":v} for v in sorted(vs)],"preferredVersion":{"groupVersion":f"{g}/{sorted(vs)[0]}","version":sorted(vs)[0]}} for g,vs in gm.items()]})
        if p[0]=="api": g,v,rest="",p[1],p[2:]
        else: g,v,rest=p[1],p[2],p[3:]
        if not rest: return self.send(self.resources(g,v))
        ns=None
        if rest[0]=="namespaces" and len(rest)>2: ns=rest[1]; rest=rest[2:]
        plural=rest[0]; name=rest[1] if len(rest)>1 else None
        kind,_=R[(g,v,plural)]
        items=[dict(i, apiVersion=(f"{g}/{v}" if g else v), kind=kind) for i in DATA[plural] if ns is None or i["metadata"].get("namespace")==ns]
        LOG.write(f"{SCEN} {self.command} {self.path}\n"); LOG.flush()
        if name:
            m=[i for i in items if i["metadata"]["name"]==name]
            if self.command=="PATCH":
                body=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                LOG.write(f"   body {json.dumps(body)}\n"); LOG.flush()
                return self.send(m[0])
            return self.send(m[0]) if m else self.send({"kind":"Status","code":404,"reason":"NotFound","message":"not found"},404)
        return self.send({"kind":kind+"List","apiVersion":(f"{g}/{v}" if g else v),"metadata":{},"items":items})
    do_GET=route; do_PATCH=route
HTTPServer(("127.0.0.1",8001),H).serve_forever()
