#![allow(dead_code)]

mod colima;
mod vagrant;
mod vbox;
mod vmware;

use crate::services::inventory::model::Machine;
use crate::services::process::CommandRunner;

pub use vagrant::{
    machine_from_entry as vagrant_machine_from_entry, vagrant_ssh_config, vagrant_ssh_config_all,
    vagrant_ssh_config_checked, SshConfigFailure, VagrantSsh,
};

pub async fn discover(runner: &dyn CommandRunner, id: &str) -> Result<Vec<Machine>, String> {
    match id {
        "colima" => colima::discover(runner).await,
        "virtualbox" => vbox::discover(runner).await,
        "vmware" => vmware::discover(runner).await,
        "vagrant" => vagrant::discover(runner).await,
        _ => Err("unsupported provider".into()),
    }
}
